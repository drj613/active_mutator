require "json"

module ActiveMutator
  class Runner
    # What discovery saw, beyond the final subject list. `scanned_files` are
    # root-relative source files after path expansion and excludes, minus
    # spec_paths; `since_candidates` are the --since diff's files among them;
    # `since_matched_all` are the since-covered subjects before --subject and
    # --no-class-level narrow them; `since_filter` is the --since SinceFilter (nil
    # without --since). The last three feed the --allow-empty verdict (#46).
    Discovery = Data.define(:subjects, :scanned_files, :since_candidates, :since_matched_all, :since_filter)

    # --audit-tests runs each killed mutant again with fail-fast off (#54).
    AUDIT_WORKER = ->(mutation, example_ids, writer) { Worker.run(mutation, example_ids, writer, audit: true) }

    SIGNALS = { "INT" => :sigint, "TERM" => :sigterm }.freeze
    # An aborted run never passes, whatever --fail-at says.
    EXIT_CODES = { sigint: 130, sigterm: 143, memory_ceiling: 3 }.freeze

    def initialize(config, reporter: nil, events: nil)
      @config = config
      @reporter = reporter || build_reporter
      @events = events || build_events
      @abort = AbortFlag.new
      @escalated = 0 # phase-2 forks, so audit forks number after them
    end

    # The traps go in first so boot, planning, and the baseline are covered
    # too, and come out last so the host gets its own handlers back.
    def call
      # One orphan check for every phase's scheduler, against the parent
      # seen as the run starts: a scheduler built later would take an
      # orphaned run's new parent as its baseline and never notice.
      @orphaned = Scheduler.parent_changed
      previous_traps = trap_signals
      events_file = open_events_file
      sampler = start_sampler
      run
    rescue Aborted => e
      aborted_exit(e)
    ensure
      sampler&.stop
      events_file&.close
      restore_traps(previous_traps)
    end

    # Returns [work_items, pre_results, phase1_ids]. phase1_ids maps each
    # planned mutation to the example ids it was scheduled against, so phase 2
    # escalation can subtract what was already run. Public for unit testing.
    def plan_work(mutations, map, ledger: nil, fingerprints: {})
      items = []
      pre_results = []
      mutations.each do |mutation|
        if ledger&.accepted?(fingerprints[mutation])
          pre_results << Result.new(mutation: mutation, status: :accepted, details: nil)
          next
        end
        example_ids = examples_for_mutation(mutation, map)
        if example_ids.empty?
          pre_results << Result.new(mutation: mutation, status: :uncovered, details: nil)
        else
          items << build_work_item(mutation, example_ids, map)
        end
      end
      phase1_ids = items.to_h { |i| [i.mutation, i.example_ids] }
      [items, pre_results, phase1_ids]
    end

    # Phase 2 of the class-body kill pipeline (public for unit testing).
    # A class-body survivor is only DECLARED after every spec file that
    # references the constant has had its shot: re-enqueue against the
    # referencing files phase 1 didn't run, and take the escalated verdict.
    #
    # `scheduler` is injectable for unit tests; in the normal run it is nil and
    # a dedicated escalation scheduler is built lazily (only when there is
    # phase-2 work) with NO on_result — escalation is a refinement pass, and
    # reporting through the live callback would print a second status char for a
    # mutant already streamed in phase 1. The final summary reflects the
    # escalated verdicts regardless.
    def escalate_class_body_survivors(results, scheduler, map, phase1_ids:)
      candidates = results.select { |r| !r.carried && r.status == :survived && r.mutation.subject.class_body? }
      # Perf gate: skip reading the whole spec suite into memory in the common
      # case of no class-body survivors. (Deleting this line is a behavioral
      # no-op — the later `items.empty?` return still guards correctness — so
      # its mutant is a known equivalent.)
      return results if candidates.empty?

      spec_contents = BaselineDelta.spec_file_contents(root: @config.root, spec_paths: @config.spec_paths)
      patterns = {} # subject file => constant-reference pattern (parsed once per file)
      items = {}
      candidates.each do |r|
        file = r.mutation.subject.file
        pattern = patterns.fetch(file) do
          patterns[file] = BaselineDelta.constant_reference_pattern(File.read(file))
        end
        next unless pattern

        ids = escalation_examples(map, spec_contents, phase1_ids.fetch(r.mutation, []), pattern)
        next if ids.empty?

        items[r.mutation] = build_work_item(r.mutation, ids, map)
      end
      return results if items.empty?

      @escalated = items.size
      # Numbered after phase 1's mutants, so seq stays unique across the run.
      scheduler ||= Scheduler.new(jobs: @config.jobs, events: @events, first_seq: phase1_ids.size + 1, abort: @abort,
                                  orphaned: orphaned)
      escalated = begin
        @events.phase(:escalating, mutants: items.size) do
          scheduler.run(items.values).to_h { |res| [res.mutation, res] }
        end
      rescue Aborted => e
        # Every phase-1 verdict is final; a half-done escalation proves nothing.
        raise e.with_results(results)
      end
      results.map do |r|
        # A replacement only ever exists for a survived candidate (items is
        # built solely from those), so no redundant status re-check is needed.
        replacement = escalated[r.mutation]
        next r unless replacement

        case replacement.status
        when :killed
          replacement
        when :survived
          extra = items[r.mutation].example_ids.map { |id| BaselineDelta.spec_file_of(id) }.uniq.size
          replacement.with(details: "escalated (+#{extra} spec files)")
        else
          # A timeout/error/skip in phase 2 did NOT prove a kill; the mutant
          # already survived phase 1, so keep that verdict rather than letting
          # an inconclusive escalation inflate the score (a :timeout counts as
          # detected in exit_code/score).
          @verdicts&.discard(r.mutation)
          r
        end
      end
    end

    # The --audit-tests pass (public for unit testing); returns the results,
    # with the audit's kills added to killed_by, and the TestAudit::Report.
    # `scheduler` is injectable like escalation's; nil builds one that runs
    # audit workers, with no on_result: no mutant gets a second status char.
    def audit_tests(results, scheduler, map, phase1_ids:)
      scheduler ||= Scheduler.new(jobs: @config.jobs, worker: AUDIT_WORKER, events: @events,
                                  first_seq: phase1_ids.size + @escalated + 1, abort: @abort, orphaned: orphaned, **killer_options)
      audit = TestAudit.new(results: results, example_ids: phase1_ids, width: @config.jobs,
                            build: ->(mutation, ids) { build_work_item(mutation, ids, map) },
                            run: scheduler.method(:run), retain_evidence: @config.incremental)
      report = @events.phase(:auditing) { audit.call }
      audited = with_audit_kills(results, report.kills).map do |result|
        evidence = audit.evidence[result.mutation]
        next result unless evidence

        result.with(passed: result.passed.merge(evidence.passed),
                    ignored: (result.ignored + evidence.ignored).uniq)
      end
      [audited, report]
    rescue Aborted => e
      # The verdicts are final and the kills seen are real; the flags need
      # a finished audit, so they go.
      raise e.with_results(with_audit_kills(results, audit.kills))
    end

    def with_audit_kills(results, kills)
      results.map do |r|
        extra = kills[r.mutation]
        extra ? r.with(killed_by: r.killed_by + extra) : r
      end
    end

    def exit_code(results)
      counts = Reporter::Terminal.counts(results)
      detected = counts.fetch(:killed) + counts.fetch(:timeout)
      covered_misses = counts.fetch(:survived) + counts.fetch(:error)
      total_misses = covered_misses + counts.fetch(:uncovered)
      return covered_misses.zero? ? 0 : 1 if !@config.fail_at && !@config.fail_at_covered
      return 1 if @config.fail_at && !meets_threshold?(detected, total_misses, @config.fail_at)
      return 1 if @config.fail_at_covered && !meets_threshold?(detected, covered_misses, @config.fail_at_covered)

      0
    end

    private

    def meets_threshold?(detected, misses, threshold)
      total = detected + misses
      total.zero? || (detected * 100.0 / total) >= threshold
    end

    def run
      @inputs = inputs = RunInputs.new(@config)
      inputs.setup if @config.incremental
      @events.phase(:boot) { boot! }
      discovery, analyses = @events.phase(:planning) do
        found = discover
        engine = Engine.new(suppression: Suppression.from_config(@config))
        analyses = @config.incremental ? inputs.analyze(found.subjects, engine: engine) : found.subjects.map { |s| engine.analyze(s) }
        [found, analyses]
      end
      subjects = discovery.subjects
      all_mutations = analyses.flat_map(&:mutations)
      rule_skipped = analyses.flat_map(&:skipped)
      @invalid_count = analyses.sum(&:invalid_count)
      # Before the empty-plan exit, so a scoped run that plans nothing warns too.
      audit = @config.audit_tests && full_run_for_audit?
      # Decide emptiness before the baseline: a scoped run that plans nothing
      # has no use for a coverage map, and building one spawns the whole spec
      # suite (#47).
      if all_mutations.empty? && rule_skipped.empty? && (@config.since || @config.subject_filter)
        return debug_plan([], []) if @config.debug_plan

        return empty_plan_exit(@invalid_count, discovery)
      end

      fingerprints = Fingerprint.for_mutations(all_mutations + rule_skipped.map(&:mutation), root: @config.root)
      @planned = all_mutations.size + rule_skipped.size
      @reporter.fingerprints = fingerprints if @reporter.respond_to?(:fingerprints=)

      if all_mutations.empty? && rule_skipped.any?
        return debug_plan([], rule_skipped) if @config.debug_plan

        rule_skipped.each { |r| @reporter.on_result(r) }
        reporting(rule_skipped) { @reporter.summary(rule_skipped, invalid_count: @invalid_count) }
        return exit_code(rule_skipped)
      end

      @map = map = Baseline.new(root: @config.root, spec_paths: @config.spec_paths, events: @events, abort: @abort,
                                inputs: inputs)
                           .coverage_map(force: @config.force_baseline)
      @reporter.coverage_map = map if @reporter.respond_to?(:coverage_map=)

      ledger = AcceptedLedger.load(@config.root)
      scanned_files = prune_scope(subjects)
      warn_stale(ledger, fingerprints.values, scanned_files)

      items, pre_results, phase1_ids = plan_work(all_mutations, map, ledger: ledger, fingerprints: fingerprints)
      pre_results.concat(rule_skipped)

      @verdicts = if @config.incremental && inputs.stable?(map)
                    VerdictStore.new(@config, map, inputs: inputs)
                  end
      if @verdicts
        items, carried = @verdicts.partition(items)
        pre_results.concat(carried)
      end
      items = apply_caps(items, fingerprints)
      return debug_plan(items, pre_results) if @config.debug_plan
      @killer_memory = KillerMemory.new(@config.root)

      # From here on a trip only records its reason. Raised at once, it could
      # land between two steps (the sample as mutating ends, the spec reads
      # before escalation) and drop every finished verdict. Each step checks
      # the flag instead and raises with the results it has.
      test_audit = nil # read after the block, for the exit code
      results = @abort.deferred do
        done = @events.phase(:mutating, mutants: items.size) { mutate(items, pre_results) }
        stop_if_tripped!(done)
        # Phase 2 runs on its own scheduler (built lazily inside), so pass nil.
        done = escalate_class_body_survivors(done, nil, map, phase1_ids: phase1_ids)
        @escalated_done = true
        stop_if_tripped!(done)
        done, test_audit = audit_tests(done, nil, map, phase1_ids: phase1_ids) if audit
        stop_if_tripped!(done)
        test_audit = test_audit&.with(fail_on_flags: @config.fail_on_no_kills)

        reporting(done) do
          prune_caches = narrowing_flags.empty? && @config.paths.empty? && @config.exclude.empty? && @config.class_level
          @killer_memory.save(subjects: prune_caches ? subjects : nil)
          @verdicts.save(done, prune: prune_caches) if @verdicts && inputs.stable?(map)
          accept_survivors!(ledger, done, fingerprints, scanned_files) if @config.accept_survivors
          # Only when it ran, so an injected reporter without the keyword still works.
          extra = test_audit ? { test_audit: test_audit } : {}
          @reporter.summary(done, invalid_count: @invalid_count, **extra)
        end
        done
      end
      # A trip after the report's own check, still inside the block, was
      # only recorded. From here on a trip raises at once.
      stop_if_tripped!(results)
      test_audit&.failing? ? 1 : exit_code(results)
    end

    def killer_options
      @killer_memory ? { killer_memory: @killer_memory } : {}
    end

    def mutate(items, pre_results)
      pre_results.each { |r| @reporter.on_result(r) }
      calibrators = if @config.adaptive_timeout
                      { parallel: TimeoutCalibrator.new, serial: TimeoutCalibrator.new }
                    end
      scheduler = Scheduler.new(jobs: @config.jobs, on_result: @reporter.method(:on_result),
                                calibrators: calibrators, events: @events, abort: @abort, orphaned: orphaned, **killer_options)
      scheduler.run(items) + pre_results
    rescue Aborted => e
      raise e.with_results(e.results + pre_results)
    end

    # The trap only trips the flag: no I/O is safe inside a handler. The
    # main loop does the killing and raises Aborted.
    def trap_signals
      SIGNALS.to_h { |sig, reason| [sig, trap(sig) { @abort.trip!(reason) }] }
    end

    # Passed back as is: a nil handler means the host ignored the signal.
    def restore_traps(previous)
      previous.each { |sig, handler| trap(sig, handler) }
    end

    # No --accept-survivors here: a partial run must not rewrite the ledger.
    # Once the report starts, a signal only records its reason: the report
    # finishes, and `--format json` stays one document. The run still exits
    # as aborted, so a memory breach or a CI cancel never passes.
    def reporting(results = [], &)
      @abort.deferred do
        @reported = true
        @events.phase(:reporting, &)
      end
      stop_if_tripped!(results)
    end

    def stop_if_tripped!(results)
      raise Aborted.new(@abort.reason, results: results) if @abort.tripped?
    end

    # No summary if the full one already went out: a signal landing after
    # the report would otherwise print a second one.
    def aborted_exit(error)
      counts = Reporter::Terminal.counts(error.results)
      @events.emit(:abort, reason: error.reason, in_flight: error.in_flight, planned: @planned,
                           counts: counts, score: Reporter::Terminal.total_score(counts))
      unless @reported
        save_aborted_verdicts(error.results)
        @reporter.summary(error.results, invalid_count: @invalid_count || 0,
                                         aborted: { reason: error.reason, in_flight: error.in_flight, planned: @planned })
      end
      EXIT_CODES.fetch(error.reason)
    end

    # A scoped run that plans nothing must not report "100%" and pass --fail-at:
    # the usual cause is a --since range or --subject filter that matched no
    # mutable code, or class-body code dropped by --no-class-level (#23 covers
    # the zero-subject case for explicit paths).
    def empty_plan_exit(invalid_count, discovery)
      reporting { @reporter.summary([], invalid_count: invalid_count, empty_plan: true) }
      causes = []
      if @config.since
        flag = @config.since_exact ? "--since-exact" : "--since"
        causes << "#{flag} #{@config.since} matched no mutable code"
      end
      causes << "--subject #{@config.subject_filter} matched no subjects" if @config.subject_filter
      causes << "--no-class-level excludes class-body code" unless @config.class_level
      warn "active_mutator: no mutants planned (#{causes.join("; ")})"
      unless @config.allow_empty
        warn "active_mutator: exiting 1; pass --allow-empty if an empty plan is expected"
        return 1
      end

      allow_empty_exit(discovery)
    end

    # --allow-empty forgives an empty plan only when the --since diff touched no
    # candidate source file (docs-only, spec-only, excluded paths), changed
    # only comments in them, or deleted code no subject spans (a removed
    # method). A candidate whose code changed but planned
    # nothing is the case worth failing on, unless the only code it touched
    # is class-body code that --no-class-level dropped. --subject alone has no
    # diff to judge, so it stays an unconditional 0.
    def allow_empty_exit(discovery)
      return 0 unless @config.since

      filter = discovery.since_filter
      matched_files = discovery.since_matched_all.map { |s| relative(s.file) }
      # A deletion no subject spans leaves nothing to mutate. One inside a
      # subject that still planned nothing falls through to the checks below.
      deleted = discovery.since_candidates.select do |file|
        filter.deletion_only?(file) && !matched_files.include?(file) &&
          Prism.parse_file(File.join(@config.root, file)).success?
      end
      # Checked only here, on the empty-plan path: it runs `git show` per file.
      commented = (discovery.since_candidates - deleted).select { |f| filter.comment_only?(f) }
      candidates = discovery.since_candidates - deleted - commented
      if candidates.empty?
        warn "active_mutator: forgiving empty plan: deletions in #{deleted.join(", ")} left no method to mutate" if deleted.any?
        warn "active_mutator: forgiving empty plan: only comments changed in #{commented.join(", ")}" if commented.any?
        return 0
      end

      if !@config.class_level && class_body_only?(discovery.since_matched_all, candidates)
        warn "active_mutator: forgiving empty plan: changed lines are class-body code and --no-class-level is set"
        return 0
      end

      warn "active_mutator: exiting 1; --allow-empty forgives an empty plan only when no candidate " \
           "source file changed. Changed: #{candidates.join(", ")}"
      1
    end

    # Every matched subject is a class body AND every candidate file has one:
    # a candidate that matched nothing (comment-only edit, deletion) must not
    # hide behind a class-body change in a different file. Candidates are
    # non-empty here, so no matches at all fails the second test on its own.
    def class_body_only?(subjects, candidates)
      matched_files = subjects.map { |s| relative(s.file) }
      subjects.all?(&:class_body?) && candidates.all? { |file| matched_files.include?(file) }
    end

    # Single source of truth for lane/timeout/variable derivation, shared by
    # phase-1 planning and phase-2 escalation so the two never drift. Lane and
    # budget come from the whole selection; only the order of the ids changes.
    def build_work_item(mutation, example_ids, map)
      lane = example_ids.any? { |id| serial_example?(id) } ? :serial : :parallel
      variable = map.time_for(example_ids) * @config.timeout_factor
      boot_extra = lane == :serial ? @config.browser_boot_seconds : 0.0
      timeout = variable + @config.timeout_floor + boot_extra
      WorkItem.new(mutation: mutation, example_ids: prioritize(mutation, example_ids, map),
                   timeout: timeout, lane: lane, variable: variable)
    end

    # Run order for the covering set: the subject's convention spec first, then
    # the cheapest top-level groups (summing only the selected examples), so a
    # killing spec is found before a slow one. Ties keep sorted-selection order.
    # Ids inside a group keep their order, and malformed ids stay their own group.
    def prioritize(mutation, example_ids, map)
      convention = convention_spec_rels(mutation.subject.file)
      groups = example_ids.group_by { |id| ExampleId.group_key(id) || id }.values
      groups.each_with_index.sort_by do |ids, position|
        [convention.include?(BaselineDelta.spec_file_of(ids.first)) ? 0 : 1, map.time_for(ids), position]
      end.flat_map(&:first)
    end

    # Spec files that textually match `pattern` (a constant-reference pattern
    # for the subject's file, built via BaselineDelta.constant_reference_pattern
    # so the escaping/word-boundary rules stay shared), minus everything phase 1
    # already ran; returned as example ids.
    #
    # Two deliberate choices: (a) matching is TEXTUAL, so a constant named in a
    # comment or string still counts — intentional, since the worst case is a
    # wasted run and the verdict stays correct; (b) unlike
    # BaselineDelta.newly_covering_candidates there is intentionally NO fan-out
    # ceiling here — a class-body survivor gets every referencing spec its shot
    # before being declared.
    def escalation_examples(map, spec_contents, phase1_example_ids, pattern)
      phase1_files = phase1_example_ids.map { |id| BaselineDelta.spec_file_of(id) }.uniq
      spec_contents.filter_map do |abs, content|
        rel = abs.delete_prefix(@config.root.chomp("/") + "/")
        next if phase1_files.include?(rel)
        next unless content.match?(pattern)

        map.examples_for_spec_file(rel)
      end.flatten.uniq.sort
    end

    def boot!
      ENV["ACTIVE_MUTATOR"] = "1"
      load_operators
      ClosureReload.cap = @config.class_level_closure_cap
      preload!
      preload_spec_helper!
    end

    # Custom operators must exist in the PARENT before Engine analysis:
    # subclassing Operators::Base self-registers, and forks inherit the
    # loaded class. `requires` can't serve — those load inside the fork's
    # setup, after mutations are already planned.
    def self.load_operators(config)
      config.operators.each do |f|
        require File.expand_path(f, config.root)
      rescue LoadError, SyntaxError => e
        raise Error, "operator file not loadable: #{f}: #{e.message}"
      end
    end

    def load_operators
      self.class.load_operators(@config)
    end

    # Line coverage attributes multi-line expressions to their statement anchor
    # line (version-dependently), so a sub-expression mutant's own lines may
    # carry no coverage at all. Look up the whole subject instead: a mutant must
    # run against every example covering any line of its method.
    def coverage_lines(mutation)
      mutation.lines.to_a | mutation.subject.line_range.to_a
    end

    # Class-body lines execute at load time, so line coverage never
    # attributes examples to them. Substitute: every example that covers ANY
    # line of the file (it must have loaded the class), plus the convention
    # spec file's examples. Phase 2 (escalation) widens further before a
    # survivor is declared.
    def examples_for_mutation(mutation, map)
      return map.examples_for(mutation.subject.file, coverage_lines(mutation)) unless mutation.subject.class_body?

      convention_examples = convention_spec_rels(mutation.subject.file)
                            .flat_map { |rel| map.examples_for_spec_file(rel) }
      (map.examples_covering_file(mutation.subject.file) | convention_examples).sort
    end

    def convention_spec_rels(file)
      rel = file.delete_prefix(@config.root.chomp("/") + "/").delete_suffix(".rb")
      rest = rel.sub(%r{\A[^/]+/}, "")
      @config.spec_paths.map { |sp| "#{sp}/#{rest}_spec.rb" }
    end

    # Only when something reads the samples. Subscribed last, so each phase
    # line prints before the sample taken at it.
    def start_sampler
      watch_memory if @config.max_rss
      return unless @events.listening?

      sampler = Sampler.new(events: @events, interval: @config.sample_interval)
      @events.subscribe(sampler)
      sampler.start
    end

    # Without --diagnostics, the 90% warning and the breach still reach stderr.
    def watch_memory
      notices = %i[memory_warning memory_ceiling]
      @events.subscribe(Diagnostics::Text.new(root: @config.root, only: notices)) unless @config.diagnostics
      @events.subscribe(MemoryCeiling.new(max_rss_kb: @config.max_rss, events: @events, abort: @abort))
    end

    # Opened per call, not per Runner, so the file is closed on every exit.
    def open_events_file
      return unless @config.events_file

      file = File.open(File.expand_path(@config.events_file, @config.root), "w")
      @events.subscribe(Diagnostics::Ndjson.new(file))
      file
    rescue SystemCallError => e
      raise Error, "cannot write --events file: #{e.message}"
    end

    def build_events
      events = Events.new
      events.subscribe(Diagnostics::Text.new(root: @config.root)) if @config.diagnostics
      events
    end

    def build_reporter
      case @config.format
      when :json then Reporter::Json.new(root: @config.root)
      when :markdown then Reporter::Markdown.new(root: @config.root, per_file: @config.markdown_per_file)
      when :stryker_json then Reporter::StrykerJson.new(root: @config.root)
      when :github then Reporter::Github.new(root: @config.root)
      else Reporter::Terminal.new
      end
    end

    def preload!
      # Workers run the test suite, so the app must boot in the test
      # environment (the development database may not even exist).
      ENV["RAILS_ENV"] ||= "test"
      @config.requires.each { |f| require File.expand_path(f, @config.root) }
      environment = File.join(@config.root, "config", "environment.rb")
      if @config.requires.empty? && File.exist?(environment)
        require environment
        Rails.application.eager_load! if defined?(Rails)
      end
    end

    def discover
      paths = @config.paths.empty? ? default_paths : @config.paths
      files = paths
        .flat_map { |p| expand_path_arg(p) }
        .uniq
        .reject { |file| excluded?(file) }
        .sort
      scanned_files = files.map { |f| relative(f) }.reject { |rel| under_spec_paths?(rel) }
      subjects = files.flat_map { |file| SubjectFinder.call(file) }
      since_candidates = []
      if @config.since
        filter = SinceFilter.new(ref: @config.since, root: @config.root, exact: @config.since_exact)
        subjects = subjects.select { |s| filter.cover?(s) }
        since_candidates = filter.changed_files & scanned_files
      end
      since_matched_all = subjects
      if @config.subject_filter
        matcher = SubjectMatcher.new(@config.subject_filter)
        subjects = subjects.select { |s| matcher.match?(s.name) }
      end
      subjects = subjects.reject(&:class_body?) unless @config.class_level
      Discovery.new(subjects: subjects, scanned_files: scanned_files,
                    since_candidates: since_candidates, since_matched_all: since_matched_all,
                    since_filter: filter)
    end

    def relative(file) = file.delete_prefix(@config.root.chomp("/") + "/")

    # Scanned entries are files, so only the "inside this directory" test
    # matters; the trailing slash keeps `spec` from swallowing `spec_tools/`.
    def under_spec_paths?(rel)
      @config.spec_paths.any? { |sp| rel.start_with?("#{sp.chomp("/")}/") }
    end

    # Positional args may be files or directories. Anything else is an error:
    # a mistyped path that silently matched nothing produced a false green
    # (0 subjects, exit 0) — see #23.
    def expand_path_arg(path)
      full = File.expand_path(path, @config.root)
      if File.file?(full)
        raise Error, "not a Ruby file: #{path}" unless full.end_with?(".rb")

        [full]
      elsif Dir.exist?(full)
        Dir[File.join(full, "**", "*.rb")]
      else
        raise Error, "no such file or directory: #{path}"
      end
    end

    def excluded?(file)
      flags = File::FNM_PATHNAME | File::FNM_EXTGLOB
      relative = file.delete_prefix(@config.root.chomp("/") + "/")
      @config.exclude.any? do |pattern|
        # Gitignore-like ergonomics: "lib/gen", "lib/gen/" and "lib/gen/**"
        # all exclude the whole subtree, not just direct children.
        dir = pattern.sub(%r{(/\*\*)?/?\z}, "")
        File.fnmatch?(pattern, relative, flags) ||
          File.fnmatch?("#{dir}/**/*", relative, flags)
      end
    end

    def default_paths
      %w[app lib].select { |p| Dir.exist?(File.join(@config.root, p)) }
    end

    def serial_example?(example_id)
      path = example_id.sub(%r{\A\./}, "")
      @config.serial_patterns.any? { |pattern| path.start_with?(pattern) }
    end

    def preload_spec_helper!
      return if @config.preload_helper == :none

      helper = if @config.preload_helper
                 File.expand_path(@config.preload_helper, @config.root)
               else
                 # Precedence: within each spec path rails_helper wins over
                 # spec_helper; earlier spec paths win over later ones — same
                 # as today for the default ["spec"].
                 @config.spec_paths
                   .flat_map { |sp| ["#{sp}/rails_helper.rb", "#{sp}/spec_helper.rb"] }
                   .map { |p| File.join(@config.root, p) }
                   .find { |p| File.exist?(p) }
               end
      return unless helper && File.exist?(helper)

      # Mirror what `bundle exec rspec` provides before a helper loads:
      # rspec-core itself (helpers call RSpec.configure at the top level) and
      # the default path (spec/) on $LOAD_PATH (rails_helper.rb relies on it
      # for its bare `require "spec_helper"`).
      require "rspec/core"
      spec_dir = File.dirname(helper)
      $LOAD_PATH.unshift(spec_dir) unless $LOAD_PATH.include?(spec_dir)
      require helper
      disarm_simplecov
    end

    # A preloaded helper commonly starts SimpleCov. Its at_exit would fire in
    # THIS parent process at the end of the mutation run, clobbering the
    # project's real coverage data, and minimum_coverage would exit(1) for a
    # bogus reason. Neutralize it.
    def disarm_simplecov
      SimpleCov.at_exit {} if defined?(SimpleCov)
    end

    # Only a run with no subject-level narrowing has fully scanned a file;
    # anything narrower must not prune (or warn about) out-of-scope entries.
    # MAINTENANCE: any future flag that narrows the mutant set below "every
    # subject in the scanned files" MUST be added to this nil-trigger list,
    # or scoped accept runs will clobber out-of-scope ledger entries (#24).
    # --no-class-level drops every class_body subject (discover), so a
    # file's class-body fingerprint is absent even though the file is scanned;
    # without this guard its accepted ledger entry looks stale and gets pruned.
    def prune_scope(subjects)
      return nil if narrowing_flags.any? || !@config.class_level

      subjects.map { |s| s.file.delete_prefix("#{@config.root}/") }.uniq
    end

    # Set by #call; the phases can also run on their own (specs).
    def orphaned = @orphaned ||= Scheduler.parent_changed

    def narrowing_flags
      flags = []
      flags << "--since/--changed" if @config.since
      flags << "--subject" if @config.subject_filter
      flags << "--max-mutants" if @config.max_mutants
      flags << "--max-per-file" if @config.max_per_file
      flags << "--max-per-line" if @config.max_per_line
      flags
    end

    # The audit judges a test by every mutant it covers, so v1 needs a full
    # plan: prune_scope's narrowing flags, plus path arguments. An incremental
    # run supplies the same plan with freshly checked or valid carried results.
    # --no-class-level is fine, since the audit judges def mutants only.
    def full_run_for_audit?
      narrowed = narrowing_flags
      narrowed << "path arguments" unless @config.paths.empty?
      return true if narrowed.empty?

      warn "active_mutator: --audit-tests needs a full run; skipping the audit (narrowed by #{narrowed.join(", ")})"
      false
    end

    def accept_survivors!(ledger, results, fingerprints, scanned_files)
      survivors = results.select { |r| r.status == :survived }.map { |r| fingerprints[r.mutation] }
      return if survivors.empty?

      ledger.accept!(survivors, fingerprints.values, scanned_files: scanned_files)
    end

    def apply_caps(items, fingerprints)
      return items unless @config.max_per_line || @config.max_per_file || @config.max_mutants

      by_mutation = items.to_h { |i| [i.mutation, i] }
      cap_result = MutantCap.apply(items.map(&:mutation), fingerprints: fingerprints,
                                                          max_per_line: @config.max_per_line,
                                                          max_per_file: @config.max_per_file,
                                                          max_mutants: @config.max_mutants,
                                                          seed: @config.seed,
                                                          last_seen: @verdicts ? @verdicts.last_seen : {})
      @planned -= cap_result.dropped_total
      @reporter.cap_report = cap_result if @reporter.respond_to?(:cap_report=)
      cap_result.mutations.map { |m| by_mutation.fetch(m) }
    end

    def save_aborted_verdicts(results)
      return unless @verdicts && @inputs.stable?(@map)

      final = if @escalated_done
                results
              else
                results.reject { |r| !r.carried && r.status == :survived && r.mutation.subject.class_body? }
              end
      @verdicts.save(final, prune: false)
    end

    def debug_plan(items, pre_results)
      plan = items.map do |i|
        { "subject" => i.mutation.subject.name, "description" => i.mutation.description,
          "file" => i.mutation.subject.file, "line" => i.mutation.line,
          "lane" => i.lane.to_s, "timeout" => i.timeout.round(2),
          "examples" => i.example_ids.size }
      end
      skipped = pre_results.group_by { |r| r.status.to_s }.transform_values(&:size)
      puts JSON.pretty_generate("planned" => plan, "pre_resolved" => skipped)
      0
    end

    def warn_stale(ledger, all_fingerprints, scanned_files)
      ledger.stale_entries(all_fingerprints, scanned_files: scanned_files).each do |entry|
        warn "active_mutator: stale accepted fingerprint (no matching mutant): #{entry.subject}, #{entry.description}"
      end
      ledger.missing_file_entries(@config.root).each do |entry|
        warn "active_mutator: accepted fingerprint references missing file: #{entry.file} (#{entry.subject})"
      end
    end
  end
end
