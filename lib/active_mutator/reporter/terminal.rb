module ActiveMutator
  module Reporter
    class Terminal
      CHARS = { killed: ".", survived: "S", timeout: "T", error: "E", uncovered: "U", accepted: "A",
                skipped: "-" }.freeze
      ABORT_LABELS = { sigint: "SIGINT", sigterm: "SIGTERM", memory_ceiling: "memory ceiling" }.freeze

      def initialize(out: $stdout)
        @out = out
      end

      def on_result(result)
        @out.print(CHARS.fetch(result.status))
      end

      # Every status key is present (zero when absent) so the block has the same
      # shape on every run, including an empty plan.
      def self.counts(results)
        tallies = results.group_by(&:status).transform_values(&:size)
        CHARS.keys.to_h { |status| [status, tallies.fetch(status, 0)] }
      end

      # `empty_plan: true` means a --since/--subject scope planned nothing: the
      # count block still prints, but there is no score to report (#45).
      # `aborted: {reason:, in_flight:, planned:}` means the run stopped early
      # and `results` holds only the mutants that finished.
      # `test_audit` is the --audit-tests TestAudit::Report, when one ran.
      def summary(results, invalid_count:, empty_plan: false, aborted: nil, test_audit: nil)
        counts = self.class.counts(results)
        @out.puts "", ""
        counts.each { |status, count| @out.puts "#{status}: #{count}" }
        carried = results.count(&:carried)
        @out.puts "carried: #{carried}" if carried.positive?
        @out.puts "invalid (discarded): #{invalid_count}"
        if aborted
          print_aborted(aborted, results)
        elsif !empty_plan
          total = self.class.format_score(self.class.total_score(counts))
          covered = self.class.format_score(self.class.covered_score(counts))
          @out.puts "Mutation score: #{total} (covered: #{covered})"
        end
        print_group("Surviving mutants:", results.select { |r| r.status == :survived })
        print_group("Errored mutants (not detected):", results.select { |r| r.status == :error })
        print_group("Timed-out mutants (counted as detected):", results.select { |r| r.status == :timeout })
        skipped = results.select { |r| r.status == :skipped }
        print_skipped(skipped) unless skipped.empty?
        stats = OperatorStats.call(results)
        noisy = stats.select { |_, s| s["survived"].positive? }
        print_operator_stats(noisy) unless noisy.empty?
        print_test_audit(test_audit) if test_audit
      end

      # A timeout is a detection (the mutant changed behavior enough to hang,
      # the same convention as Stryker and PIT). An error is a non-verdict:
      # scoring it as a pass let a broken worker read as 100%.
      # Total score counts uncovered mutants in the denominator; covered score
      # excludes them. Both return nil when nothing in their denominator ran.
      def self.total_score(counts)
        score_ratio(counts, include_uncovered: true)
      end

      def self.covered_score(counts)
        score_ratio(counts, include_uncovered: false)
      end

      def self.score(counts)
        total_score(counts)
      end

      def self.format_score(value)
        value ? format("%.1f%%", value * 100) : "n/a"
      end

      def self.score_ratio(counts, include_uncovered:)
        detected = counts.fetch(:killed, 0) + counts.fetch(:timeout, 0)
        uncovered = include_uncovered ? counts.fetch(:uncovered, 0) : 0
        denominator = detected + counts.fetch(:survived, 0) + uncovered + counts.fetch(:error, 0)
        return nil if denominator.zero?

        detected.to_f / denominator
      end
      private_class_method :score_ratio

      # "71.3% (412 of 764 mutants)": the total score over the finished mutants,
      # and how many finished out of the plan (unknown if planning never ended).
      def self.partial_score(results, planned)
        label = format_score(total_score(counts(results)))
        "#{label} (#{results.size}#{" of #{planned}" if planned} mutants)"
      end

      def self.in_flight_label(entry)
        "##{entry[:seq]} #{entry[:subject]} (#{entry[:file]}:#{entry[:line]}) #{entry[:description]}"
      end

      private

      # Never labeled "Mutation score:", so nothing scraping the log can take
      # a partial run for a finished one.
      def print_aborted(aborted, results)
        @out.puts "", "Run aborted (#{ABORT_LABELS.fetch(aborted[:reason])}): partial results"
        unless aborted[:in_flight].empty?
          @out.puts "In flight (stopped before a verdict):"
          aborted[:in_flight].each { |entry| @out.puts "  #{self.class.in_flight_label(entry)}" }
        end
        @out.puts "Partial mutation score: #{self.class.partial_score(results, aborted[:planned])}"
      end

      def print_operator_stats(stats)
        @out.puts "", "Equivalent-rate by operator (survived / (killed + survived)):"
        stats.sort_by { |_, s| -s["equivalent_rate"] }.each do |operator, s|
          @out.puts format("  %-24s %5.1f%%  (%d survived / %d killed)",
                           operator, s["equivalent_rate"] * 100, s["survived"], s["killed"])
        end
      end

      def print_group(title, group)
        return if group.empty?

        @out.puts "", title
        group.each do |result|
          m = result.mutation
          @out.puts "", "  #{m.subject.name} (#{m.subject.file}:#{m.line})"
          @out.puts "    #{m.description}"
          @out.puts "    - #{m.original_snippet}"
          @out.puts "    + #{m.edit.replacement}"
          @out.puts "    (#{result.details})" if result.details
        end
      end

      # "No kills observed", not "useless": the example may guard something
      # no mutant reached, or kill only mutants the audit could not judge.
      def print_test_audit(report)
        unless report.flagged.empty?
          @out.puts "", "Tests with no kills observed (they pass against mutants other tests kill):"
          report.flagged.each do |flag|
            @out.puts "  #{flag.location} (#{flag.id})"
            @out.puts "    killable mutants covered: #{flag.killable}, kills: 0"
          end
        end
        @out.puts "", "Test audit: #{report.flagged.size} with no kills observed, #{report.cleared} killed a mutant, " \
                      "#{report.ignored.size} ignored, #{report.not_judged.size} not judged (#{report.mutants_run} audit runs)"
        @out.puts "--fail-on-no-kills: failing the run" if report.failing?
      end

      def print_skipped(skipped)
        @out.puts "", "Skipped mutants (not counted in the score):"
        by_rule, other = skipped.partition(&:rule)
        by_rule.group_by(&:rule)
               .sort_by { |rule, group| [-group.size, rule] }
               .each { |rule, group| @out.puts "  #{rule}: #{group.size}" }
        other.each do |result|
          m = result.mutation
          @out.puts "  #{m.subject.name} (#{m.subject.file}:#{m.line}): #{result.details}"
        end
      end
    end
  end
end
