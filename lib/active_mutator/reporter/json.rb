require "json"

module ActiveMutator
  module Reporter
    class Json
      SCORE_STATUSES = {
        "detected" => %w[killed timeout].freeze,
        "total" => %w[killed timeout survived uncovered error].freeze,
        "covered" => %w[killed timeout survived error].freeze,
        "excluded" => %w[accepted skipped].freeze
      }.freeze

      attr_writer :fingerprints, :cap_report

      def initialize(root: nil, out: $stdout, fingerprints: nil, cap_report: nil)
        @root = root
        @out = out
        @fingerprints = fingerprints
        @cap_report = cap_report
      end

      def on_result(result); end

      # An empty plan has no score (null) and its own exit_reason, so a CI
      # consumer can tell "nothing to mutate" from "everything was killed" (#45).
      # An aborted run has `complete: false`, and its score covers only the
      # mutants that finished (null if none did). `test_audit` is null unless
      # --audit-tests ran.
      def summary(results, invalid_count:, empty_plan: false, aborted: nil, test_audit: nil)
        counts = Terminal.counts(results)
        total = Terminal.total_score(counts)
        covered = Terminal.covered_score(counts)
        fps = @fingerprints || Fingerprint.for_mutations(results.map(&:mutation), root: @root)
        @out.puts JSON.pretty_generate(
          "complete" => aborted.nil?,
          "score" => total,
          "score_total" => total,
          "score_covered" => covered,
          "score_statuses" => SCORE_STATUSES,
          "counts" => counts.transform_keys(&:to_s),
          "carried" => results.count(&:carried),
          "invalid" => invalid_count,
          "operators" => OperatorStats.call(results),
          "results" => results.map { |r| serialize(r, fps) },
          "capped" => @cap_report ? @cap_report.dropped_total : 0,
          "capped_files" => @cap_report ? @cap_report.dropped_by_file : {},
          "in_flight" => aborted ? aborted[:in_flight] : [],
          "planned" => aborted ? aborted[:planned] : results.size,
          "exit_reason" => exit_reason(counts, empty_plan, aborted, test_audit),
          "test_audit" => test_audit && serialize_audit(test_audit)
        )
      end

      private

      def exit_reason(counts, empty_plan, aborted, test_audit)
        return aborted[:reason] == :memory_ceiling ? "memory_ceiling" : "interrupted" if aborted
        return "empty_plan" if empty_plan
        return "unaccepted_survivors" if counts[:survived].positive?
        return "worker_errors" if counts[:error].positive?
        return "no_kills_observed" if test_audit&.failing?

        "clean"
      end

      def serialize_audit(report)
        {
          "mutants_run" => report.mutants_run,
          "cleared" => report.cleared,
          "no_kills_observed" => report.flagged.map do |flag|
            { "id" => flag.id, "location" => flag.location, "killable_mutants" => flag.killable, "kills" => 0 }
          end,
          "ignored" => report.ignored,
          "not_judged" => report.not_judged
        }
      end

      def serialize(result, fps)
        m = result.mutation
        {
          "id" => fps.fetch(m).id,
          "operator" => m.edit.operator,
          "subject" => m.subject.name,
          "status" => result.status.to_s,
          "description" => m.description,
          "file" => m.subject.file,
          "path" => relative_path(m.subject.file),
          "line" => m.line,
          "original" => m.original_snippet,
          "replacement" => m.edit.replacement,
          "details" => result.details,
          "rule" => result.rule,
          "killed_by" => result.killed_by,
          "carried" => result.carried,
          "seconds" => result.seconds,
          "peak_rss_kb" => result.peak_rss_kb
        }
      end

      def relative_path(file)
        return file unless @root

        file.delete_prefix("#{@root.chomp("/")}/")
      end
    end
  end
end
