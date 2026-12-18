require "tmpdir"

RSpec.describe ActiveMutator::CLI do
  describe ".parse" do
    it "builds a default config" do
      config = described_class.parse([])
      expect(config.paths).to eq([])
      expect(config.since).to be_nil
      expect(config.since_exact).to be(false)
      expect(config.subject_filter).to be_nil
      expect(config.format).to eq(:terminal)
      expect(config.jobs).to be > 0
      expect(config.force_baseline).to be(false)
      expect(config.incremental).to be(false)
      expect(config.skip).to eq([])
      expect(config.ignore).to eq(operators: [], subjects: [])
      expect(config.root).to eq(Dir.pwd)
    end

    it "parses all flags" do
      config = described_class.parse(
        %w[app lib --since origin/main --subject Foo#bar --jobs 4
           --format json --require ./config/environment --force-baseline
           --timeout-factor 3 --timeout-floor 5]
      )
      expect(config.paths).to eq(%w[app lib])
      expect(config.since).to eq("origin/main")
      expect(config.subject_filter).to eq("Foo#bar")
      expect(config.jobs).to eq(4)
      expect(config.format).to eq(:json)
      expect(config.requires).to eq(["./config/environment"])
      expect(config.force_baseline).to be(true)
      expect(config.timeout_factor).to eq(3.0)
      expect(config.timeout_floor).to eq(5.0)
    end

    it "defaults adaptive_timeout to true" do
      expect(described_class.parse([]).adaptive_timeout).to be true
    end

    it "parses --no-adaptive-timeout" do
      expect(described_class.parse(["--no-adaptive-timeout"]).adaptive_timeout).to be false
    end

    it "defaults the v1.1 fields" do
      config = described_class.parse([])
      expect(config.preload_helper).to be_nil
      expect(config.serial_patterns).to eq(["spec/system/", "spec/features/"])
      expect(config.browser_boot_seconds).to eq(15.0)
      expect(config.accept_survivors).to be(false)
    end

    it "parses the v1.1 flags" do
      config = described_class.parse(
        %w[--preload-helper spec/other_helper.rb --serial-pattern spec/browser/
           --browser-boot-seconds 30 --accept-survivors]
      )
      expect(config.preload_helper).to eq("spec/other_helper.rb")
      expect(config.serial_patterns).to eq(["spec/browser/"])
      expect(config.browser_boot_seconds).to eq(30.0)
      expect(config.accept_survivors).to be(true)
    end

    it "parses --no-preload-helper as :none" do
      expect(described_class.parse(%w[--no-preload-helper]).preload_helper).to eq(:none)
    end

    it "parses --format stryker-json" do
      expect(described_class.parse(["--format", "stryker-json"]).format).to eq(:stryker_json)
    end

    it "parses --format markdown and --markdown-per-file" do
      config = described_class.parse(["--format", "markdown", "--markdown-per-file", "3"])
      expect(config.format).to eq(:markdown)
      expect(config.markdown_per_file).to eq(3)
      expect(described_class.parse([]).markdown_per_file).to eq(7)
      expect(described_class.parse(["--markdown-per-file", "1"]).markdown_per_file).to eq(1)
      expect { described_class.parse(["--markdown-per-file", "0"]) }
        .to raise_error(OptionParser::InvalidArgument, /--markdown-per-file must be >= 1/)
    end

    it "defaults jobs to half the CPU count, minimum 1" do
      allow(Etc).to receive(:nprocessors).and_return(8)
      expect(described_class.parse([]).jobs).to eq(4)
      allow(Etc).to receive(:nprocessors).and_return(1)
      expect(described_class.parse([]).jobs).to eq(1)
    end

    it "parses --format github" do
      expect(described_class.parse(["--format", "github"]).format).to eq(:github)
    end

    it "documents every option in --help" do
      out = StringIO.new
      orig = $stdout
      $stdout = out
      begin
        expect { described_class.parse(["--help"]) }.to raise_error(SystemExit)
      ensure
        $stdout = orig
      end
      help = out.string
      expect(help).to include("Usage: active_mutator [paths] [options]")
      [
        "Mutate only methods changed since git REF (from merge base)",
        "Mutate only methods changed against REF directly (two-dot diff)",
        "Mutate uncommitted work (alias for --since HEAD, plus untracked files)",
        "Mutate matching subjects: Foo::Bar#baz, Foo::Bar, Foo::Bar*, Foo::Bar#*",
        "Concurrent workers (default: half the CPU count)",
        "Output format",
        "Max survivors/uncovered per file shown inline in markdown output (default: 7)",
        "File to require before mutating (repeatable; adds to config-file requires)",
        "Ruby file defining a custom operator, loaded before analysis (repeatable)",
        "Mutate class-level code: macros, constants, DSL lambdas (default: on)",
        "Exit 0 if total mutation score >= SCORE even with misses (default: any survivor/error fails)",
        "Exit 0 if covered mutation score >= SCORE (ignores uncovered mutants)",
        "Ignore cached coverage map",
        "Reuse verdicts for unchanged mutants",
        "After a full run, find tests that cover killed mutants but never kill one (slower; meant for nightly runs)",
        "Run the audit (--audit-tests) and exit 1 if it flags any test",
        "Timeout = baseline time * F + floor",
        "Minimum timeout seconds",
        "Spec helper to preload in the parent (default: auto-detect)",
        "Skip spec-helper preload",
        "Covering-path prefix that forces the serial lane (repeatable; replaces defaults on first use)",
        "Directory holding spec files, relative to root (repeatable; replaces the default spec/ on first use)",
        "Extra timeout budget for serial-lane mutants",
        "Scale timeout budgets from observed worker wall times (default: on)",
        "Record surviving mutants into the acceptance ledger",
        "Skip files matching glob, relative to root (repeatable)",
        "Deterministically sample N mutants across files (round-robin)",
        "Cap mutants per file (seeded deterministic pick)",
        "Cap mutants per source line (seeded deterministic pick)",
        "Seed for deterministic mutant selection when caps drop mutants (default: 0)",
        "Print the planned mutant list as JSON and exit",
        "Print phase, mutant, and memory lines to stderr",
        "Write run events to FILE as NDJSON, one object per line",
        "Seconds between memory samples with --diagnostics, --events, or --max-rss (default: 5)",
        "Stop the run (exit 3) when the gem's total memory reaches SIZE: 6G, 6144M, or MB; warns at 90%",
        "Exit 0 when --since/--subject plan no mutants and the --since diff changed no code " \
        "in a mutable source file (default: exit 1)"
      ].each { |desc| expect(help).to include(desc) }
    end

    it "accumulates repeated --serial-pattern flags after replacing the defaults" do
      config = described_class.parse(
        %w[--serial-pattern spec/browser/ --serial-pattern spec/slow/]
      )
      expect(config.serial_patterns).to eq(["spec/browser/", "spec/slow/"])
    end

    it "defaults spec_paths to [\"spec\"]" do
      expect(described_class.parse([]).spec_paths).to eq(["spec"])
    end

    it "replaces the default on the first --spec-path and appends after" do
      config = described_class.parse(["--spec-path", "engines/foo/spec", "--spec-path", "test"])
      expect(config.spec_paths).to eq(["engines/foo/spec", "test"])
    end

    it "normalizes trailing slashes in --spec-path" do
      expect(described_class.parse(["--spec-path", "test/"]).spec_paths).to eq(["test"])
    end

    it "normalizes repeated trailing slashes in --spec-path" do
      expect(described_class.parse(["--spec-path", "test//"]).spec_paths).to eq(["test"])
    end

    it "prints the version and exits 0 for --version" do
      code = nil
      run = lambda do
        ActiveMutator::CLI.run(["--version"])
      rescue SystemExit
        # OptionParser's built-in handler exits the process; that must not
        # happen (and RSpec would silently swallow it mid-example).
        :system_exit
      end
      expect { code = run.call }
        .to output("active_mutator #{ActiveMutator::VERSION}\n").to_stdout
      expect(code).to eq(0)
    end

    it "rejects a blank --spec-path entry" do
      expect { described_class.parse(["--spec-path", ""]) }
        .to raise_error(OptionParser::InvalidArgument, /must not be blank/)
    end

    it "rejects a slash-only --spec-path entry" do
      expect { described_class.parse(["--spec-path", "/"]) }
        .to raise_error(OptionParser::InvalidArgument, /must not be blank/)
    end

    it "rejects an empty spec_paths list from a stubbed config" do
      allow(ActiveMutator::ConfigFile).to receive(:load).and_return(spec_paths: [])
      expect { described_class.parse([]) }
        .to raise_error(OptionParser::InvalidArgument, /--spec-path list must not be empty/)
    end

    it "aliases --changed to --since HEAD" do
      expect(described_class.parse(%w[--changed]).since).to eq("HEAD")
    end

    it "parses --since-exact and clears since_exact when --since or --changed follows" do
      exact = described_class.parse(%w[--since-exact origin/main])
      expect(exact.since).to eq("origin/main")
      expect(exact.since_exact).to be(true)

      expect(described_class.parse(%w[--since-exact origin/main --since main]).since_exact).to be(false)
      changed = described_class.parse(%w[--since-exact origin/main --changed])
      expect([changed.since, changed.since_exact]).to eq(["HEAD", false])
    end

    it "collects repeatable --exclude patterns" do
      config = described_class.parse(["lib", "--exclude", "lib/generated/**", "--exclude", "**/legacy/*"])
      expect(config.exclude).to eq(["lib/generated/**", "**/legacy/*"])
    end

    it "defaults exclude to empty" do
      expect(described_class.parse([]).exclude).to eq([])
    end

    it "parses --audit-tests, off by default" do
      expect(described_class.parse([]).audit_tests).to be(false)
      expect(described_class.parse(["--audit-tests"]).audit_tests).to be(true)
    end

    it "parses --fail-on-no-kills, which turns the audit on" do
      expect(described_class.parse([]).fail_on_no_kills).to be(false)
      config = described_class.parse(["--fail-on-no-kills"])
      expect([config.fail_on_no_kills, config.audit_tests]).to eq([true, true])
    end

    it "parses --max-mutants and rejects non-positive values" do
      expect(described_class.parse(["--max-mutants", "50"]).max_mutants).to eq(50)
      expect(described_class.parse(["--max-mutants", "1"]).max_mutants).to eq(1)
      expect { described_class.parse(["--max-mutants", "0"]) }
        .to raise_error(OptionParser::InvalidArgument, /--max-mutants must be >= 1/)
    end

    it "parses --max-per-file, --max-per-line, and --seed" do
      defaults = described_class.parse([])
      expect([defaults.max_per_file, defaults.max_per_line, defaults.seed]).to eq([nil, nil, 0])

      cfg = described_class.parse(["--max-per-file", "7", "--max-per-line", "1", "--seed", "42"])
      expect([cfg.max_per_file, cfg.max_per_line, cfg.seed]).to eq([7, 1, 42])

      expect(described_class.parse(["--max-per-file", "1"]).max_per_file).to eq(1)
      expect(described_class.parse(["--max-per-line", "1"]).max_per_line).to eq(1)
      expect { described_class.parse(["--max-per-file", "0"]) }
        .to raise_error(OptionParser::InvalidArgument, /--max-per-file must be >= 1/)
      expect { described_class.parse(["--max-per-line", "0"]) }
        .to raise_error(OptionParser::InvalidArgument, /--max-per-line must be >= 1/)
    end

    it "defaults max_mutants to nil" do
      expect(described_class.parse([]).max_mutants).to be_nil
    end

    it "parses --debug-plan" do
      expect(described_class.parse(["--debug-plan"]).debug_plan).to be true
    end

    it "defaults debug_plan to false" do
      expect(described_class.parse([]).debug_plan).to be false
    end

    it "parses --fail-at as a float" do
      expect(described_class.parse(["--fail-at", "92.5"]).fail_at).to eq(92.5)
    end

    it "accepts --fail-at at the range boundaries" do
      expect(described_class.parse(["--fail-at", "0"]).fail_at).to eq(0.0)
      expect(described_class.parse(["--fail-at", "100"]).fail_at).to eq(100.0)
    end

    it "rejects --fail-at outside 0..100" do
      expect { described_class.parse(["--fail-at", "101"]) }
        .to raise_error(OptionParser::InvalidArgument, /must be within 0\.\.100/)
      expect { described_class.parse(["--fail-at", "-1"]) }
        .to raise_error(OptionParser::InvalidArgument, /must be within 0\.\.100/)
    end

    it "defaults fail_at to nil" do
      expect(described_class.parse([]).fail_at).to be_nil
    end

    it "parses --fail-at-covered within 0..100 and rejects out-of-range values" do
      expect(described_class.parse([]).fail_at_covered).to be_nil
      expect(described_class.parse(["--fail-at-covered", "0"]).fail_at_covered).to eq(0.0)
      expect(described_class.parse(["--fail-at-covered", "92.5"]).fail_at_covered).to eq(92.5)
      expect(described_class.parse(["--fail-at-covered", "100"]).fail_at_covered).to eq(100.0)
      expect { described_class.parse(["--fail-at-covered", "101"]) }
        .to raise_error(OptionParser::InvalidArgument, /must be within 0\.\.100/)
      expect { described_class.parse(["--fail-at-covered", "-1"]) }
        .to raise_error(OptionParser::InvalidArgument, /must be within 0\.\.100/)
    end

    it "collects repeatable --operator paths" do
      config = described_class.parse(%w[--operator ./ops/a.rb --operator ./ops/b.rb])
      expect(config.operators).to eq(["./ops/a.rb", "./ops/b.rb"])
    end

    it "defaults operators to empty" do
      expect(described_class.parse([]).operators).to eq([])
    end

    it "defaults class_level on with cap 10" do
      config = described_class.parse([])
      expect(config.class_level).to be(true)
      expect(config.class_level_closure_cap).to eq(10)
    end

    it "turns class-level mutation off with --no-class-level" do
      expect(described_class.parse(["--no-class-level"]).class_level).to be(false)
    end

    it "samples every 5 seconds unless --sample-interval says otherwise, and rejects zero" do
      expect(described_class.parse([]).sample_interval).to eq(5.0)
      expect(described_class.parse(%w[--sample-interval 0.5]).sample_interval).to eq(0.5)
      expect { described_class.parse(%w[--sample-interval 0]) }
        .to raise_error(OptionParser::InvalidArgument, /--sample-interval must be > 0/)
    end

    it "reads --max-rss as kB from G, M, or plain MB, none by default, and rejects anything else" do
      expect(described_class.parse([]).max_rss).to be_nil
      expect(described_class.parse(%w[--max-rss 6G]).max_rss).to eq(6 * 1024 * 1024)
      expect(described_class.parse(%w[--max-rss 6144M]).max_rss).to eq(6144 * 1024)
      expect(described_class.parse(%w[--max-rss 512]).max_rss).to eq(512 * 1024)
      %w[6GB lots 0 -1G].each do |bad|
        expect { described_class.parse(["--max-rss", bad]) }
          .to raise_error(OptionParser::InvalidArgument, /--max-rss takes a size like 6G, 6144M, or 6144 \(MB\)/)
      end
    end

    it "takes an --events file, none by default" do
      expect(described_class.parse([]).events_file).to be_nil
      expect(described_class.parse(%w[--events tmp/run.ndjson]).events_file).to eq("tmp/run.ndjson")
    end

    it "defaults diagnostics off and turns it on with --diagnostics" do
      expect(described_class.parse([]).diagnostics).to be(false)
      expect(described_class.parse(["--diagnostics"]).diagnostics).to be(true)
    end

    it "defaults allow_empty off and turns it on with --allow-empty" do
      expect(described_class.parse([]).allow_empty).to be(false)
      expect(described_class.parse(["--allow-empty"]).allow_empty).to be(true)
    end
  end

  describe "config file layering" do
    around do |ex|
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) { ex.run }
      end
    end

    it "seeds defaults from .active_mutator.yml" do
      File.write(".active_mutator.yml", "jobs: 3\nfail_at: 85\n")
      config = described_class.parse([])
      expect(config.jobs).to eq(3)
      expect(config.fail_at).to eq(85.0)
    end

    it "lets CLI flags override file values" do
      File.write(".active_mutator.yml", "jobs: 3\nformat: json\n")
      config = described_class.parse(["--jobs", "7", "--format", "terminal"])
      expect(config.jobs).to eq(7)
      expect(config.format).to eq(:terminal)
    end

    it "lets --serial-pattern replace file-provided serial_patterns" do
      File.write(".active_mutator.yml", "serial_patterns:\n  - spec/system/\n")
      config = described_class.parse(["--serial-pattern", "spec/browser/"])
      expect(config.serial_patterns).to eq(["spec/browser/"])
    end

    it "surfaces config file errors as exit code 2 via run" do
      File.write(".active_mutator.yml", "bogus_key: 1\n")
      expect { @code = described_class.run([]) }.to output(/unknown config key/).to_stderr
      expect(@code).to eq(2)
    end

    it "accumulates --require flags onto file-provided requires" do
      File.write(".active_mutator.yml", "requires:\n  - a.rb\n")
      config = described_class.parse(["--require", "b.rb"])
      expect(config.requires).to eq(["a.rb", "b.rb"])
    end

    it "works with no config file present" do
      expect(described_class.parse([]).fail_at).to be_nil
    end

    it "reads events_file from the config file" do
      File.write(".active_mutator.yml", "events_file: tmp/run.ndjson\n")
      expect(described_class.parse([]).events_file).to eq("tmp/run.ndjson")
    end

    it "reads diagnostics from the config file" do
      File.write(".active_mutator.yml", "diagnostics: true\n")
      expect(described_class.parse([]).diagnostics).to be(true)
    end

    it "reads allow_empty from the config file" do
      File.write(".active_mutator.yml", "allow_empty: true\n")
      expect(described_class.parse([]).allow_empty).to be(true)
    end

    it "normalizes trailing slashes in a config-file spec_paths value" do
      File.write(".active_mutator.yml", "spec_paths:\n  - test/\n")
      config = described_class.parse([])
      expect(config.spec_paths).to eq(["test"])
    end
  end

  describe ".run" do
    it "returns exit code 2 with a message on unknown flags" do
      code = nil
      expect { code = described_class.run(["--nope"]) }
        .to output(/invalid option/).to_stderr
      expect(code).to eq(2)
    end

    it "exits 2 on BaselineFailed even when --allow-empty is passed" do
      runner = instance_double(ActiveMutator::Runner)
      allow(ActiveMutator::Runner).to receive(:new).and_return(runner)
      allow(runner).to receive(:call).and_raise(
        ActiveMutator::BaselineFailed, "partial baseline run failed, fix the suite before mutating"
      )

      code = nil
      expect do
        expect { code = described_class.run(["--allow-empty"]) }
          .not_to output.to_stdout
      end.to output(/partial baseline run failed/).to_stderr
      expect(code).to eq(2)
    end

    describe "verdicts subcommands" do
      around do |ex|
        Dir.mktmpdir do |dir|
          @root = File.realpath(dir)
          Dir.chdir(@root) { ex.run }
        end
      end

      it "merges stores via `verdicts merge OUT IN...` and prints the merged count" do
        a = File.join(@root, "a.json")
        b = File.join(@root, "b.json")
        out = File.join(@root, "out.json")
        allow(ActiveMutator::VerdictStore).to receive(:merge).with(out, [a, b]).and_return(12)

        code = nil
        expect { code = described_class.run(["verdicts", "merge", out, a, b]) }
          .to output("Merged 12 verdict entries into #{out}\n").to_stdout
        expect(code).to eq(0)
      end

      it "prunes stores via `verdicts prune` with --older-than and prints counts" do
        allow(ActiveMutator::VerdictStore).to receive(:prune)
          .and_return(entries_removed: 5, contexts_removed: 2, entries_kept: 10)

        code = nil
        expect { code = described_class.run(["verdicts", "prune", "--older-than", "30d"]) }
          .to output("Pruned 5 verdict entries (2 stale contexts removed, 10 kept)\n").to_stdout
        expect(code).to eq(0)
        expect(ActiveMutator::VerdictStore).to have_received(:prune)
          .with(an_instance_of(ActiveMutator::Config), older_than: 30 * 86_400.0)
      end

      it "documents `verdicts prune --help`" do
        out = StringIO.new
        orig = $stdout
        $stdout = out
        begin
          expect { described_class.run(["verdicts", "prune", "--help"]) }.to raise_error(SystemExit)
        ensure
          $stdout = orig
        end
        expect(out.string).to include(
          "Usage: active_mutator verdicts prune [--older-than DURATION]",
          "Remove entries older than DURATION (e.g. 30d, 24h, 30m, 60s)"
        )
      end

      it "exits 2 on invalid verdicts subcommands, durations, or unexpected arguments" do
        {
          ["verdicts"] => /usage: active_mutator verdicts <merge\|prune> \[options\]/,
          ["verdicts", "bogus"] => /usage: active_mutator verdicts <merge\|prune> \[options\]/,
          ["verdicts", "prune", "--older-than", "0d"] => /--older-than takes a duration like 30d, 24h, 30m, or 60s/,
          ["verdicts", "prune", "extra", "more"] => /unexpected arguments: extra more/
        }.each do |argv, pattern|
          code = nil
          expect { code = described_class.run(argv) }.to output(pattern).to_stderr
          expect(code).to eq(2)
        end
      end
    end
  end
end
