module ActiveMutator
  module Reporter
    class Markdown
      DEFAULT_PER_FILE = 7
      ACTIONABLE = %i[survived uncovered].freeze

      attr_writer :fingerprints

      def initialize(root: nil, per_file: DEFAULT_PER_FILE, out: $stdout, fingerprints: nil)
        @root = root
        @per_file = per_file
        @out = out
        @fingerprints = fingerprints
      end

      def on_result(_result)
      end

      def summary(results, invalid_count:, empty_plan: false, aborted: nil, test_audit: nil)
        counts = Terminal.counts(results)
        @out.puts "## Mutation Testing Summary"
        @out.puts ""
        print_headline(results, counts, empty_plan, aborted)
        @out.puts ""
        @out.puts counts_line(counts, results, invalid_count)

        actionable = results.select { |r| ACTIONABLE.include?(r.status) }
        fps = @fingerprints || Fingerprint.for_mutations(results.map(&:mutation), root: @root)
        actionable.group_by { |r| relative_path(r.mutation.subject.file) }.each do |path, group|
          print_file_section(path, group, fps)
        end

        return if counts.fetch(:survived).zero?

        @out.puts ""
        @out.puts "To accept equivalent survivors, re-run with `--accept-survivors` " \
                  "(e.g. `bundle exec active_mutator --since origin/main --accept-survivors` or " \
                  "`--changed --accept-survivors`) and commit `#{AcceptedLedger::FILENAME}`."
      end

      private

      def print_headline(results, counts, empty_plan, aborted)
        if aborted
          @out.puts "Run aborted (#{Terminal::ABORT_LABELS.fetch(aborted[:reason])}) — " \
                    "Partial mutation score: #{Terminal.partial_score(results, aborted[:planned])}"
        elsif empty_plan
          @out.puts "No mutants planned."
        else
          total = Terminal.format_score(Terminal.total_score(counts))
          covered = Terminal.format_score(Terminal.covered_score(counts))
          @out.puts "**Mutation score:** #{total} total · #{covered} covered"
        end
      end

      def counts_line(counts, results, invalid_count)
        parts = counts.map { |status, count| "#{status}: #{count}" }
        carried = results.count(&:carried)
        parts << "carried: #{carried}" if carried.positive?
        parts << "invalid: #{invalid_count}"
        parts.join(" · ")
      end

      def print_file_section(path, group, fps)
        @out.puts ""
        @out.puts "### #{code_span(path)}"
        shown = group.first(@per_file)
        rest = group.drop(@per_file)
        shown.each { |r| print_mutant(path, r, fps.fetch(r.mutation)) }
        return if rest.empty?

        @out.puts ""
        @out.puts "<details>"
        @out.puts "<summary>#{rest.size} more</summary>"
        rest.each { |r| print_mutant(path, r, fps.fetch(r.mutation)) }
        @out.puts "</details>"
      end

      def print_mutant(path, result, fingerprint)
        m = result.mutation
        @out.puts ""
        @out.puts "<!-- active_mutator:#{fingerprint.id} -->"
        @out.puts "- #{code_span("#{path}:#{m.line}")} · #{code_span(m.subject.name)} · " \
                  "#{result.status} · #{code_span(m.description)}"
        @out.puts ""
        @out.puts code_block("diff", format_diff(m))
      end

      def format_diff(mutation)
        orig_lines = diff_lines("- ", mutation.original_snippet)
        repl_lines = diff_lines("+ ", mutation.edit.replacement)
        (orig_lines + repl_lines).join("\n")
      end

      def diff_lines(prefix, text)
        return [prefix] if text.empty?

        text.split("\n", -1).map { |line| "#{prefix}#{line}" }
      end

      def code_span(text)
        clean = text.gsub(/[\r\n]+/, " ")
        return "` `" if clean.empty?

        max_run = clean.scan(/`+/).map(&:length).max || 0
        ticks = "`" * (max_run + 1)
        pad = clean.start_with?("`") || clean.end_with?("`") ? " " : ""
        "#{ticks}#{pad}#{clean}#{pad}#{ticks}"
      end

      def code_block(lang, body)
        ticks = "`" * ([2, *body.scan(/`+/).map(&:length)].max + 1)
        "#{ticks}#{lang}\n#{body}\n#{ticks}"
      end

      def relative_path(file)
        return file unless @root

        file.delete_prefix("#{@root.chomp("/")}/")
      end
    end
  end
end
