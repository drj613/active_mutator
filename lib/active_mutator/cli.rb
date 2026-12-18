require "optparse"

module ActiveMutator
  module CLI
    def self.run(argv)
      # Handled before OptionParser: its built-in --version handler prints
      # "version unknown" and exits the process.
      if argv.include?("--version")
        puts "active_mutator #{VERSION}"
        return 0
      end

      sub, *rest = argv
      return run_verdicts(rest) if sub == "verdicts"

      Runner.new(parse(argv)).call
    rescue OptionParser::ParseError, Error => e
      warn "active_mutator: #{e.message}"
      2
    end

    def self.run_verdicts(argv)
      action, *args = argv
      case action
      when "merge"
        out, *ins = args
        count = VerdictStore.merge(out, ins)
        puts "Merged #{count} verdict entries into #{out}"
        0
      when "prune"
        older_than = nil
        leftover = OptionParser.new do |o|
          o.banner = "Usage: active_mutator verdicts prune [--older-than DURATION]"
          o.on("--older-than DURATION", "Remove entries older than DURATION (e.g. 30d, 24h, 30m, 60s)") do |v|
            parsed = VerdictStore.parse_duration(v)
            raise OptionParser::InvalidArgument, "--older-than takes a duration like 30d, 24h, 30m, or 60s" unless parsed

            older_than = parsed
          end
        end.parse(args)
        raise OptionParser::InvalidArgument, "unexpected arguments: #{leftover.join(" ")}" unless leftover.empty?

        stats = VerdictStore.prune(parse([]), older_than: older_than)
        puts "Pruned #{stats[:entries_removed]} verdict entries " \
             "(#{stats[:contexts_removed]} stale contexts removed, #{stats[:entries_kept]} kept)"
        0
      else
        raise Error, "usage: active_mutator verdicts <merge|prune> [options]"
      end
    end

    def self.parse(argv)
      options = {
        # Half the cores, not all of them: each worker pays full RSpec setup,
        # and system-spec workers boot a browser + app server. Full-core
        # oversubscription starves workers of CPU and turns slow-but-honest
        # kills into false timeouts (observed on a real Rails monolith).
        since: nil, since_exact: false, subject_filter: nil, jobs: [Etc.nprocessors / 2, 1].max,
        format: :terminal,
        # Budgets derive from baseline times measured warm and unloaded; the
        # factor must absorb parallel-load slowdown, and the floor the fork's
        # boot cost (RSpec setup + spec file loading).
        requires: [], timeout_factor: 8.0, timeout_floor: 10.0, force_baseline: false,
        preload_helper: nil, serial_patterns: ["spec/system/", "spec/features/"],
        spec_paths: ["spec"],
        browser_boot_seconds: 15.0, accept_survivors: false, exclude: [],
        max_mutants: nil, max_per_file: nil, max_per_line: nil, seed: 0, debug_plan: false, fail_at: nil, fail_at_covered: nil, adaptive_timeout: true,
        operators: [], class_level: true, class_level_closure_cap: 10, allow_empty: false,
        diagnostics: false, events_file: nil, sample_interval: 5.0, max_rss: nil, audit_tests: false,
        fail_on_no_kills: false, markdown_per_file: 7, skip: [],
        ignore: { operators: [], subjects: [] }
      }
      options.merge!(ConfigFile.load(Dir.pwd))
      paths = OptionParser.new do |o|
        o.banner = "Usage: active_mutator [paths] [options]"
        o.on("--since REF", "Mutate only methods changed since git REF (from merge base)") do |v|
          options[:since] = v
          options[:since_exact] = false
        end
        o.on("--since-exact REF", "Mutate only methods changed against REF directly (two-dot diff)") do |v|
          options[:since] = v
          options[:since_exact] = true
        end
        o.on("--changed", "Mutate uncommitted work (alias for --since HEAD, plus untracked files)") do
          options[:since] = "HEAD"
          options[:since_exact] = false
        end
        o.on("--subject NAME", "Mutate matching subjects: Foo::Bar#baz, Foo::Bar, Foo::Bar*, Foo::Bar#*") { |v| options[:subject_filter] = v }
        o.on("--jobs N", Integer, "Concurrent workers (default: half the CPU count)") { |v| options[:jobs] = v }
        o.on("--format FMT", ConfigFile::FORMATS, "Output format") { |v| options[:format] = v.tr("-", "_").to_sym }
        o.on("--markdown-per-file N", Integer,
             "Max survivors/uncovered per file shown inline in markdown output (default: 7)") do |v|
          raise OptionParser::InvalidArgument, "--markdown-per-file must be >= 1" unless v >= 1
          options[:markdown_per_file] = v
        end
        o.on("--require FILE", "File to require before mutating (repeatable; adds to config-file requires)") { |v| options[:requires] << v }
        o.on("--operator FILE", "Ruby file defining a custom operator, loaded before analysis (repeatable)") { |v| options[:operators] << v }
        o.on("--[no-]class-level", "Mutate class-level code: macros, constants, DSL lambdas (default: on)") { |v| options[:class_level] = v }
        o.on("--incremental", "Reuse verdicts for unchanged mutants") { options[:incremental] = true }
        o.on("--force-baseline", "Ignore cached coverage map") { options[:force_baseline] = true }
        o.on("--timeout-factor F", Float, "Timeout = baseline time * F + floor") { |v| options[:timeout_factor] = v }
        o.on("--timeout-floor S", Float, "Minimum timeout seconds") { |v| options[:timeout_floor] = v }
        o.on("--preload-helper FILE", "Spec helper to preload in the parent (default: auto-detect)") { |v| options[:preload_helper] = v }
        o.on("--no-preload-helper", "Skip spec-helper preload") { options[:preload_helper] = :none }
        o.on("--serial-pattern PAT", "Covering-path prefix that forces the serial lane (repeatable; replaces defaults on first use)") do |v|
          options[:serial_patterns] = [] unless options[:serial_patterns_replaced]
          options[:serial_patterns_replaced] = true
          options[:serial_patterns] << v
        end
        o.on("--spec-path DIR", "Directory holding spec files, relative to root (repeatable; replaces the default spec/ on first use)") do |v|
          options[:spec_paths] = [] unless options[:spec_paths_replaced]
          options[:spec_paths_replaced] = true
          options[:spec_paths] << v
        end
        o.on("--browser-boot-seconds S", Float, "Extra timeout budget for serial-lane mutants") { |v| options[:browser_boot_seconds] = v }
        o.on("--[no-]adaptive-timeout", "Scale timeout budgets from observed worker wall times (default: on)") { |v| options[:adaptive_timeout] = v }
        o.on("--accept-survivors", "Record surviving mutants into the acceptance ledger") { options[:accept_survivors] = true }
        o.on("--exclude PAT", "Skip files matching glob, relative to root (repeatable)") { |v| options[:exclude] << v }
        o.on("--max-mutants N", Integer, "Deterministically sample N mutants across files (round-robin)") do |v|
          raise OptionParser::InvalidArgument, "--max-mutants must be >= 1" unless v >= 1
          options[:max_mutants] = v
        end
        o.on("--max-per-file N", Integer, "Cap mutants per file (seeded deterministic pick)") do |v|
          raise OptionParser::InvalidArgument, "--max-per-file must be >= 1" unless v >= 1
          options[:max_per_file] = v
        end
        o.on("--max-per-line N", Integer, "Cap mutants per source line (seeded deterministic pick)") do |v|
          raise OptionParser::InvalidArgument, "--max-per-line must be >= 1" unless v >= 1
          options[:max_per_line] = v
        end
        o.on("--seed N", Integer, "Seed for deterministic mutant selection when caps drop mutants (default: 0)") do |v|
          options[:seed] = v
        end
        o.on("--debug-plan", "Print the planned mutant list as JSON and exit") { options[:debug_plan] = true }
        o.on("--audit-tests", "After a full run, find tests that cover killed mutants but never kill one " \
                              "(slower; meant for nightly runs)") { options[:audit_tests] = true }
        o.on("--fail-on-no-kills", "Run the audit (--audit-tests) and exit 1 if it flags any test") do
          options[:audit_tests] = options[:fail_on_no_kills] = true
        end
        o.on("--allow-empty",
             "Exit 0 when --since/--subject plan no mutants and the --since diff changed no code " \
             "in a mutable source file (default: exit 1)") { options[:allow_empty] = true }
        o.on("--diagnostics", "Print phase, mutant, and memory lines to stderr") { options[:diagnostics] = true }
        o.on("--events FILE", "Write run events to FILE as NDJSON, one object per line") { |v| options[:events_file] = v }
        o.on("--sample-interval S", Float,
             "Seconds between memory samples with --diagnostics, --events, or --max-rss (default: 5)") do |v|
          raise OptionParser::InvalidArgument, "--sample-interval must be > 0" unless v.positive?
          options[:sample_interval] = v
        end
        o.on("--max-rss SIZE", "Stop the run (exit 3) when the gem's total memory reaches SIZE: 6G, 6144M, " \
                               "or MB; warns at 90%") do |v|
          kb = MemoryCeiling.parse_kb(v)
          raise OptionParser::InvalidArgument, "--max-rss takes a size like 6G, 6144M, or 6144 (MB)" unless kb

          options[:max_rss] = kb
        end
        o.on("--fail-at SCORE", Float,
             "Exit 0 if total mutation score >= SCORE even with misses (default: any survivor/error fails)") do |v|
          raise OptionParser::InvalidArgument, "--fail-at must be within 0..100" unless (0..100).cover?(v)
          options[:fail_at] = v
        end
        o.on("--fail-at-covered SCORE", Float,
             "Exit 0 if covered mutation score >= SCORE (ignores uncovered mutants)") do |v|
          raise OptionParser::InvalidArgument, "--fail-at-covered must be within 0..100" unless (0..100).cover?(v)
          options[:fail_at_covered] = v
        end
      end.parse(argv)
      options.delete(:serial_patterns_replaced)
      options.delete(:spec_paths_replaced)
      options[:spec_paths] = options[:spec_paths].map { |sp| sp.sub(%r{/+\z}, "") }
      raise OptionParser::InvalidArgument, "--spec-path list must not be empty" if options[:spec_paths].empty?
      if options[:spec_paths].any? { |sp| sp.strip.empty? }
        raise OptionParser::InvalidArgument, "--spec-path entries must not be blank"
      end

      Config.new(paths: paths, root: Dir.pwd, **options)
    end
  end
end
