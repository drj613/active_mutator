# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [Unreleased]

## [0.10.0] - 2026-12-18

- Report both the total mutation score (counting `uncovered` mutants in the
  denominator) and the covered score across terminal, JSON, and Markdown
  reports. `--fail-at` now checks the total score; add `--fail-at-covered` to
  gate on the covered score instead. JSON exposes `score` (total),
  `score_total`, `score_covered`, and `score_statuses` (#62).
- Add opt-in `skip` AST suppression rules (`logging`, `memo_guard`,
  `visibility`, `empty_guard`, `message_string`) and `ignore` patterns
  (`operators`, `subjects`) in `.active_mutator.yml`, plus `--skip RULE` and
  `--no-skip` CLI overrides. Suppressed mutants are matched before splicing
  and reported as `skipped` with their `rule` (#63).
- Add `--max-per-file N`, `--max-per-line N`, and `--seed N` (default `0`) for
  deterministic seeded sampling, and spread `--max-mutants N` round-robin
  across files instead of taking the first `N` in path order. Caps apply after
  pre-resolved mutants and `--incremental` carried verdicts are set aside so
  capped incremental runs resume remaining mutants across runs; JSON reports
  the dropped count in `capped` (`0` when uncapped) with per-file counts in
  `capped_files`. Because `planned` includes carried verdicts, callers should
  check `capped > 0` rather than comparing `planned` to `--max-mutants`.
  Resuming a capped range requires `--incremental` (pass
  `--force-baseline --incremental` to rebuild coverage while keeping verdict
  reuse); timeouts and worker errors are not cached and count against the cap.
  Aborted `--incremental` runs (`SIGTERM`, `SIGINT`, `--max-rss`) save
  finalized verdicts completed before the abort (`prune: false`, excluding
  un-escalated class-body survivors before Phase 2 finishes). After a setup
  change (`Gemfile.lock`, `db/schema.rb`, etc.) starts a new context file,
  prior `.active_mutator/verdicts/*.json` stores steer capped runs toward
  mutants with no stored verdict (and then oldest `updated_at`) first
  (#64, #74).
- Store `--incremental` verdicts per context hash under
  `.active_mutator/verdicts/<context>.json` (schema v3), and add
  `active_mutator verdicts merge` and `active_mutator verdicts prune
  [--older-than DURATION]` for parallel CI matrix jobs (#65).
- Add `--format markdown` (and `--markdown-per-file N`, default `7`) for
  upsertable GitHub PR comments with summary metrics, fenced `-`/`+` diffs,
  `<details>` folding, and a copy-paste `--accept-survivors` command. JSON
  results also add stable `id`, `operator`, and root-relative `path` fields
  (#66).
- `--since REF` now diffs from the merge base (`REF...HEAD`) so changes on
  `REF` after the branch point are not mutated; add `--since-exact REF` for
  the previous two-dot diff (`REF..HEAD`) and warn with fetch instructions on
  shallow clones when the merge base is missing (#67).

## [0.9.1] - 2026-12-11

- Partial baseline refreshes no longer re-run examples from deleted or
  missing spec files when a source file they covered also changed (#60).

## [0.9.0] - 2026-11-30

- Remember verified killing examples across runs and try their groups first.
- Add `--incremental` to carry kills, survivors, and audit evidence forward
  when the mutant and its covering tests are unchanged.

## [0.8.0] - 2026-11-23

- `--audit-tests` lists tests that cover killed mutants but never kill one,
  such as a test with no `expect`. After a full run, each killed method-level
  mutant runs once more against the covering tests not yet seen to kill,
  with fail-fast off; a test is cleared the first time it kills. The terminal
  and GitHub reports add a "Tests with no kills observed" section, and the
  JSON report adds a `test_audit` key (`null` without the flag). Scoped runs
  warn and skip the audit. The exit code doesn't change. Part of #54.
- Tag a test `active_mutator: :no_kill_ok` (on the example or its group) to
  keep it off the audit's list. It's counted as ignored instead, in the
  terminal count line and in a new `test_audit.ignored` JSON list.
- `--fail-on-no-kills` turns on `--audit-tests` and exits `1` if the audit
  flags any untagged test. The JSON `exit_reason` is `no_kills_observed`
  when the run has no survivors or worker errors.
- The Stryker report adds `killedBy` to each killed mutant whose killer is
  known, and each JSON result adds a `killed_by` list (empty when no test is
  known to have killed it).
- A killed mutant with no known killer now says why in its `details`: the
  run failed outside any example (a spec file that failed to load, or a
  raising suite or context hook), or RSpec exited nonzero with no covering
  example failing.
- Workers now run the `at_exit` hooks the tests register, so a test that
  starts a server and stops it in `at_exit` no longer leaves one running per
  mutant. Hooks inherited from the parent process still never run. RSpec's
  autorun stays off in workers, and a SimpleCov that the spec files start
  (under `--no-preload-helper`) is disarmed there as it is in the parent.
- A worker that runs past its timeout now gets SIGTERM first, so its
  `at_exit` hooks run, and SIGKILL only if it is still there 3 seconds
  later. It still counts as a timeout, timed at the deadline.
- A worker that has sent its report keeps that verdict even if its
  `at_exit` hooks, or a process it spawned, keep it alive. It gets 3
  seconds to exit, then SIGTERM and SIGKILL, instead of the rest of its
  timeout. Before, a slow hook could run it past its deadline and turn a
  survivor into a timeout.
- A run whose parent is already pid 1 when it starts, such as one started
  detached or under a container's init, no longer aborts at once with
  "parent process died". The run now aborts when its parent changes.

## [0.7.1] - 2026-10-30

- A mutant's covering top-level groups now run in priority order: the
  subject's convention spec first, then the cheapest groups by baseline time
  of the selected examples. The worker reports the example that killed a
  mutant, and the next mutant of the same subject starts with that example's
  top-level group, so a kill ends the fork sooner. The selected examples,
  static timeout budgets, and result statuses are unchanged. Part of #52.
- **Changed:** the order of top-level groups inside a worker differs from a
  plain `rspec` run. A spec that relies on another top-level group having run
  first can now behave differently. Faster kills also feed the adaptive
  timeout calibrator lower utilization samples, so its scale may settle lower
  (it never drops below the static budget).
- Self-mutation runs preserve the worker's group-selection and reporting
  helpers before inserting a mutant. Mutations of those helpers now run
  their killing specs and report their results correctly.

## [0.7.0] - 2026-10-05

- `--diagnostics` prints a timestamped line to stderr for each phase
  (`boot`, `planning`, `baseline`, `coverage_load`, `mutating`,
  `escalating`, `reporting`), each mutant's start and end (pid, lane,
  budget, status, seconds, peak memory), and memory samples. If a CI run
  dies, the last lines show the phase and the mutants it was in. See
  [Run diagnostics](docs/guides/diagnostics.md).
- `--events FILE` writes the same events as NDJSON, one object per line,
  flushed as they happen. The schema is versioned (`"v": 1`) and
  documented in the diagnostics guide. It is the public contract; there is
  no Ruby hook API.
- Memory samples cover the parent, every live worker, and the baseline
  child, every `--sample-interval` seconds (default 5) and at each phase
  boundary. Linux reads RSS, peak, and Pss from `/proc`, plus
  `MemAvailable`, swap, memory pressure, and load. macOS uses one `ps` call
  per sample. On Linux the total uses Pss, so pages shared with forks
  count once.
- `--max-rss SIZE` (`6G`, `6144M`, or plain MB; config key `max_rss`)
  warns once at 90% and stops the run at 100% with exit code 3. It also
  checks coverage.json's size before parsing it, because the parse blocks
  sampling and signals until it returns.
- SIGINT and SIGTERM now stop the run cleanly in any phase, not just while
  mutating. The baseline child and every running worker are killed with
  their whole process groups, and the reporter prints the finished mutants
  with the in-flight ones listed and a `Partial mutation score:` line.
- **Changed:** SIGTERM now exits 143 instead of 130. SIGINT still exits 130.
- **Changed:** custom reporters must accept an `aborted:` keyword on
  `summary` (`{reason:, in_flight:, planned:}`). It is passed only when a
  run stops early, the same way `empty_plan:` is.
- `--format json` adds `complete`, `in_flight`, and `planned`, the
  `interrupted` and `memory_ceiling` exit reasons, and `seconds` and
  `peak_rss_kb` for each result. `--format github` adds one
  `::error title=Mutation run aborted::` annotation for a stopped run.
  `--format stryker-json` reports only the mutants that finished.
- The baseline parses coverage.json once per path instead of up to seven
  times (a partial refresh took 7 parses, a full rebuild 3), and the
  parent no longer keeps the old map in memory while the child runs. On a large suite this was the difference between fitting in
  the runner's memory and an OOM kill.
- The baseline child is now started with `Process.spawn` and polled, so
  its pid is known for sampling and killing.
- `--since` now treats a pure deletion as an edit to the method around it: a
  subject whose lines span both sides of the deleted spot is mutated, like
  any other change to it. Deleting a whole method matches only the class
  around it, never its neighbors. `--allow-empty` forgives a file that only
  lost code when no subject spans the deletion (e.g. a removed method in a
  class with no class-level code). Files that fail to parse and methods
  excluded by `--subject` still fail an empty run.

## [0.6.1] - 2026-09-23

- The baseline coverage map now skips gem files even when gems are installed
  under the project root (e.g. `bundle config set --local path vendor/bundle`
  on CI). It checks every `Gem.path` entry and `Bundler.bundle_path`. Before,
  every loaded gem file was recorded per example, which on a large suite
  pushed the baseline past the runner's memory and got the job killed (#49).
- `--allow-empty` now forgives an empty `--since` plan when the only changes
  in the candidate files are comments or blank lines, added or deleted. It
  compares the Ruby tokens at the ref against the working copy with comments
  dropped, so a `#` line inside a heredoc still counts as code. Magic
  comments (`# frozen_string_literal: true`) and files that fail to parse
  also count as code. A deletion-only code edit still exits 1 (#49).

## [0.6.0] - 2026-09-21

- A `--since`/`--subject` run that plans zero mutants now exits before the
  baseline is built or refreshed, so no spec process is spawned. Subject
  discovery and the scope filters run ahead of the baseline (#47).
- Every empty `--since`/`--subject` plan prints the normal zero-count summary
  block (all statuses at 0, `invalid (discarded): 0`) with no
  `Mutation score:` line, whatever the exit code. The JSON reporter emits its
  normal object with `score: null` and `exit_reason: "empty_plan"`; the
  github and stryker-json reporters emit their normal empty output. JSON
  `counts` now always carries all seven status keys (zero when absent)
  instead of only the statuses seen, so the shape is stable across runs.
  Custom reporters must accept an `empty_plan:` keyword on `summary` (#45).
- `--allow-empty` now judges the `--since` diff instead of forgiving every
  empty plan. It exits 0 only when the diff touched no candidate source file
  (a changed or untracked `.rb` inside the scanned paths, outside spec paths,
  not excluded), or when `--no-class-level` dropped the only class-body code
  the diff touched. A candidate that changed but planned nothing exits 1 and
  the warning names the file(s); a comment-only edit in a source file counts
  as a change, and so does a deletion-only edit (the `--since` line map
  still ignores pure deletions, but the file now counts as touched). The
  `--no-class-level` forgiveness requires every candidate file to have
  matched a class-body subject. `--subject` alone still exits 0
  unconditionally. `--changed` follows the same rule (#46).

## [0.5.0] - 2026-09-02

- Defs inside ActiveSupport::Concern blocks now get def-level subjects:
  `class_methods do` defs are `Scope::ClassMethods#name` subjects (inserted on
  that module, like `module ClassMethods`), and `included`/`prepended` defs
  are inserted via closure reload. They survive `--no-class-level`, and the
  class-body subject no longer double-covers them.
- A `--since`/`--subject` run that plans zero mutants no longer reports
  "Mutation score: 100.0%" and exits 0; it warns with the cause (including
  `--no-class-level`) and exits 1. `--allow-empty` opts back into exit 0.
- Incremental baseline refresh no longer loses examples added to a spec file
  that changed in the same edit as a source file it covers: RSpec ran only the
  file's old example ids, so the new examples were never attached to the
  coverage map and mutants only they kill showed up as survivors.
- Forked workers set `PGGSSENCMODE=disable` (unless already set): on macOS,
  libpq's GSS negotiation after `fork()` segfaulted every def-level mutant
  into "worker exited without reporting". That message now also carries the
  last 20 lines of the worker's stderr, so the real crash is visible.
- Errored mutants count as not detected: they enter the score denominator,
  fail the run (exit 1, or via `--fail-at`), set the JSON `exit_reason` to
  `worker_errors`, and are listed with their details in the terminal summary.
  `error: 7, killed: 0` no longer prints "Mutation score: 100.0%".
- Timed-out mutants still count as detected, but the terminal summary now
  lists each one with its elapsed time and budget so a hang and a tight
  budget look different.

## [0.4.1] - 2026-08-31

- GitHub annotations for surviving mutants now render as a multi-line diff
  (`- original` / `+ replacement`) with a plain-English hint, instead of a
  pipe-separated one-liner.
- `StatementDeletion` no longer mutates statements containing a heredoc;
  deleting the node range left the heredoc body behind as unparseable text.

## [0.4.0] - 2026-08-10

- `--spec-path` / `spec_paths` config: spec discovery, coverage baseline,
  phase-2 escalation, and helper preload now honor non-standard spec
  directories (#35). Default (`spec/`) unchanged. Changing `spec_paths`
  between runs forces a full baseline; empty lists are a config error.
- Equivalent-mutant ledger re-audited (#34): 15 previously-accepted mutants
  are now killed by real tests, every remaining entry re-justified, and 12
  previously-untracked full-run survivors recorded as equivalent (47 → 45).
- An aborted baseline suite (e.g. output piped through a closed pipe) is no
  longer stamped as a fresh coverage map; the run now fails loudly instead
  of silently reporting every mutant uncovered.
- Class-body convention specs are discovered under every configured spec
  path, not just the first.
- Blank `--spec-path` entries are rejected; `--version` prints the version.

## [0.3.0] - 2026-07-30

### Added

- **Class-level mutation** (`#2`): Rails-style macros (`validates`, `scope`),
  constants, and DSL lambdas are now mutated, not just method bodies. Files
  with exactly one top-level class/module (Zeitwerk shape) get a `:class_body`
  subject covering their class-level code. Enabled by default; turn off with
  `--no-class-level`.
- **Closure reload**: class-level code can't be re-run with `class_eval`
  (re-running `validates` accumulates a validator), so the worker
  `remove_const`s the target plus its ObjectSpace closure — includers,
  subclasses, extenders — and re-evals their files in dependency-first order,
  mutated source for the target and pristine source for the rest.
  `class_level_closure_cap` (default 10) bounds how large that closure may get.
- **`ActiveSupport::Concern` DSL blocks**: code inside `included` and
  `class_methods` blocks is mutated (`#31`).
- **`skipped` status** for mutants whose closure can't be reloaded faithfully
  (over cap, reopened constant, anonymous or native attacher). Skipped mutants
  are left out of the score and shown by both reporters (`Ignored` in Stryker
  JSON).
- Class-body survivors are escalated to specs that reference the subject's
  constant before being reported as survivors, so a mutant that only a
  convention-named spec covers isn't miscounted.

### Fixed

- Worker requires the subject file before inserting a mutation, so RSpec's
  `described_class` binds to the reloaded object and non-preloaded projects
  keep working.
- Gemspec dependency bounds: `prism` is pinned `>= 0.30, < 2` (it is on 1.x, so
  `~> 0.30` would have excluded it) and the duplicate `homepage_uri` metadata
  entry is gone.

### Known limits

Only Zeitwerk-shaped files are covered — multi-constant files and core-class
reopens are out (`#32`). Code inside arbitrary blocks is not mutated (`#31`).
By-value constant captures (`ALIAS = SomeClass`) and `refine`-based modules go
stale across a reload.

## [0.2.0] - 2026-07-20

### Added

- **Operator plugin API**: define custom operators by subclassing
  `ActiveMutator::Operators::Base` (subclassing is registration), loaded
  via the repeatable `--operator FILE` flag or the `operators:` config-file
  key. Relative paths resolve against the project root. See
  `docs/guides/custom-operators.md`. The `Base` helpers (`edit`,
  `loc_range`) and `Edit` members are semver-stable from this release.
- **Heredoc mutation**: plain heredocs with a nonempty (dedented) body get
  an "empty heredoc body" mutant. Interpolated heredocs are untouched.
- **`class << self` mutation**: defs inside `class << self` within a
  constant scope are now discovered as singleton subjects and re-inserted
  through the singleton class. `class << obj` and top-level `class << self`
  stay skipped, as do classes/modules declared inside `class << self`
  (their constants live on the singleton class and are unreachable by
  name).
- **Nested def mutation**: bodies of defs nested inside another def are
  mutated under the outer subject (a nested def re-executes on every outer
  call, so a separate subject would produce phantom survivors).
- **Broader CallSwap pack**: `all?` → `any?`, `take` ↔ `drop`,
  `min_by` ↔ `max_by`, `sort` → `reverse`, `detect`/`find` → `first`.
- **Project config file**: `.active_mutator.yml` at the project root,
  layered under CLI flags (flags win).
- `--fail-at SCORE`: opt-in gate — exit 0 when the mutation score meets
  the threshold even with survivors.
- **Adaptive timeout calibration** (on by default, `--no-adaptive-timeout`
  to disable): grow-only budget scaling (1x–4x) from observed worker wall
  times, so parallel-load slowdown doesn't turn honest kills into false
  timeouts.
- Delta refresh now re-runs non-covering spec files that reference a
  changed file's constants, closing the newly-covering-example blind spot.
- `--format stryker-json` (mutation-testing-report-schema v2) and
  `--format github` (PR annotations for survivors).
- Per-operator equivalent-rate metric in run summaries.
- Subject expression language for `--subject` (`Foo::Bar#baz`, `Foo::Bar`,
  `Foo::Bar*`, `Foo::Bar#*`).
- `--exclude PAT` glob filtering (gitignore-like recursive semantics),
  `--max-mutants N` deterministic sampling, and `--debug-plan` dry run.
- Per-method opt-out via a `# active_mutator:skip` comment on the line
  above a def.
- Benchmark harness (`bin/bench`, `bin/bench-diff`) with a cross-run
  Stryker report differ.

### Fixed

- Positional path arguments: nonexistent paths error out, non-Ruby file
  args are rejected, overlapping path args are deduplicated.
- Scoped `--accept-survivors` no longer clobbers out-of-scope ledger
  entries; accepted fingerprints referencing missing files warn.
- Covering-example lookup widened to the subject's whole line range.
- Scheduler tolerates non-Hash JSON payloads from workers.
- Unloadable operator files and operators raising during analysis fail
  with attributed, friendly errors instead of raw stack traces.

## [0.1.1] - 2026-07-13

### Fixed

- Orphan watchdog: if the parent process is killed in a way it cannot trap
  (SIGKILL, closed terminal, CI teardown), the scheduler now detects the
  reparenting, kills all running workers, and aborts. Before this fix an
  orphaned run kept forking through the whole mutant queue unsupervised,
  which could exhaust the machine's CPU.
- The `.active_mutator/` cache directory now writes its own `.gitignore`
  on creation, so host projects can never commit the disposable coverage
  cache by accident.

## [0.1.0] - 2026-07-10

Initial release.

### Added

- Prism-based subject discovery: every instance, class, and singleton
  method (`def`) in target files, scoped by constant nesting.
- Source-span mutation engine: byte-range text edits against original file
  content, with a Prism re-parse validity gate (no unparser).
- Eight-operator catalog: `ConditionalBoundary`, `ConditionForcing`,
  `LogicalOperator`, `Literal`, `StatementDeletion`, `EarlyReturn`,
  `CallSwap` (including a Rails-aware pack: `present?`/`blank?`,
  `save`/`save!`), and `NegationRemoval`.
- Instrumented-baseline coverage map (cache format v2) mapping every
  source line to its covering RSpec examples and per-example run times.
- Incremental delta refresh: file-level, digest-driven partial re-runs
  instead of a full baseline re-run on every change, with `--force-baseline`
  as the full-recovery escape hatch.
- Fork-per-mutant kill pipeline: the parent preloads the application and
  spec helper once. Each mutant is inserted and exercised in an isolated
  fork against only its covering examples.
- World-group filtering so a fork runs only the example groups belonging to
  its covering spec files, never the full inherited `RSpec.world`.
- SimpleCov disarm in the parent process, and `ENV["ACTIVE_MUTATOR"] = "1"`
  set on every active_mutator process for host-project guards.
- Serial lane for browser-covered mutants (`spec/system/`, `spec/features/`
  by default), with its own timeout budget bump.
- Per-mutant timeout budget derived from baseline example times
  (`--timeout-factor`, `--timeout-floor`).
- `--changed` (uncommitted + untracked work) and `--since REF` (diff-scoped)
  subject filtering, plus `--subject NAME` for single-method runs.
- Committed acceptance ledger (`.active_mutator_accepted.json`) with
  ordinal-disambiguated fingerprints, `--accept-survivors`, and an
  `accepted` result status excluded from the mutation score.
- Terminal and JSON reporters; `killed`/`survived`/`timeout`/`error`/
  `uncovered`/`accepted` statuses, `invalid` mutant discarding, and a
  `--changed`-driven agent workflow (`docs/skills/mutation-check.md`).
- `active_mutator` executable and library API for programmatic use.
