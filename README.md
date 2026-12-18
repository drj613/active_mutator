# active_mutator

[![Gem Version](https://badge.fury.io/rb/active_mutator.svg)](https://rubygems.org/gems/active_mutator)

Mutation testing for Ruby, built on [Prism](https://github.com/ruby/prism).
Open source, RSpec-integrated, Rails-first. Available on
[RubyGems](https://rubygems.org/gems/active_mutator).

active_mutator mutates your code one small change at a time (`>` becomes `>=`,
`&&` becomes `||`, a statement gets deleted, a condition gets forced, and so
on). It runs exactly the examples that cover the mutated line, and reports
every mutant your suite fails to kill. A surviving mutant is a behavior
change no test notices: a precise, machine-verified test gap.

## A surviving mutant, in one example

```ruby
def discount(total)
  return 0 if total < 100
  total / 10
end
```

```ruby
it { expect(calc.discount(50)).to eq(0) }
it { expect(calc.discount(200)).to eq(20) }
```

Both examples pass. Line coverage on `discount` is 100%. Run active_mutator
and one mutant survives anyway:

```
Surviving mutants:

  Calculator#discount (lib/calculator.rb:11)
    replace `<` with `<=`
    - total < 100
    + total <= 100
```

Nothing in the test suite calls `discount(100)`, the one input where `<`
and `<=` disagree. The tests pass, and coverage is green. But the boundary
is still unverified. That gap is invisible to coverage and obvious to
mutation testing. Add `it { expect(calc.discount(100)).to eq(0) }` and the
mutant is killed.

## What is mutation testing?

Coverage answers "did a test run this line?" Mutation testing answers "would
a test *notice* if this line were wrong?" That is a different, and usually
more useful, question.

active_mutator applies one small, syntactically valid change to your code
(a "mutant") and re-runs only the examples that cover it. If a test fails,
the mutant is **killed**: your tests correctly reject that wrong behavior.
If every covering test still passes, the mutant **survived**: something
changed and nothing noticed. A survivor is not a hypothetical. It is the
exact line, the exact before and after diff, and proof that no assertion
depends on the difference.

Total mutation score is `(killed + timeout) / (killed + timeout + survived + uncovered + error)`
(counting uncovered mutants as misses), and covered score leaves `uncovered` out:
`(killed + timeout) / (killed + timeout + survived + error)`. `accepted` and
`skipped` stay out of both.
100% is usually not the right target. Some mutants are behaviorally
*equivalent* to the original and can never be killed by any test. That is
why active_mutator has a committed acceptance ledger. It lets you close
survivors out with a stated reason instead of chasing an unreachable score.

Full primer, including the origin of the technique and further reading:
**[`docs/guides/what-is-mutation-testing.md`](docs/guides/what-is-mutation-testing.md)**.

## Install

```ruby
# Gemfile
group :development, :test do
  gem "active_mutator"
end
```

Requires Ruby 3.2 or later, RSpec, and a green suite. Linux/macOS (MRI fork).

## Quick start

```bash
bundle install
bundle exec active_mutator app/models/calculator.rb
```

The first run performs an instrumented baseline of your suite to build the
coverage map. The map is cached in `.active_mutator/` and refreshed
incrementally after that (see
[`docs/guides/how-it-works.md`](docs/guides/how-it-works.md)).
Then each mutant runs in its own fork against only its covering examples.
Top-level groups run the group that last killed a sibling mutant first,
then the subject's convention spec, then the cheapest remaining groups by
baseline time. A kill ends the fork sooner. Specs that depend on
another top-level group having run first can behave differently; see
[how it works](docs/guides/how-it-works.md).

### Reading the output

```
$ bundle exec active_mutator app/models/calculator.rb

.....S..T...U..A....

killed: 14
survived: 1
timeout: 1
error: 0
uncovered: 1
accepted: 1
invalid (discarded): 2
Mutation score: 88.2% (covered: 93.8%)

Surviving mutants:

  Calculator#discount (app/models/calculator.rb:9)
    replace `<` with `<=`
    - total < 100
    + total <= 100
```

Each character on the progress line is one mutant, printed as it finishes:

| Char | Status | Meaning |
|---|---|---|
| `.` | `killed` | a covering test failed. Good, the mutant is dead |
| `S` | `survived` | every covering test passed. This is a test gap |
| `T` | `timeout` | ran past its time budget. Counts as detected (the mutant likely made a loop never end), and the summary lists each one with elapsed vs budget so a tight budget is visible |
| `E` | `error` | the worker crashed, or the mutated code raised outside a test assertion. Not detected: counts against the score and fails the run |
| `U` | `uncovered` | no test executes the mutated line at all. This is coverage debt, worse than a survivor |
| `A` | `accepted` | matches a known-equivalent entry in the acceptance ledger. Excluded from the score |

`invalid` mutants (edits that don't even re-parse as valid Ruby) are
discarded before scheduling and reported as a count only.

| Exit | When |
|---|---|
| `0` | no unaccepted survivors or errors (only `uncovered` or `accepted` results count as clean), or the total score meets `--fail-at` (or covered score meets `--fail-at-covered`) |
| `1` | unaccepted survivors or errors (with `--fail-at` / `--fail-at-covered`, when the respective score is below it, including uncovered misses for `--fail-at`), or an empty plan (below) |
| `2` | a usage or setup problem: a bad flag or config file, or a red baseline suite |
| `3` | the run reached `--max-rss` and stopped |
| `130` | the run was stopped by SIGINT (Ctrl-C) |
| `143` | the run was stopped by SIGTERM (130 before 0.7.0) |

A stopped run (`3`, `130`, `143`) kills its child processes, prints the
summary for the mutants that finished with a `Partial mutation score:`
line in place of `Mutation score:`, and never passes, whatever `--fail-at`
says. See [Run diagnostics](docs/guides/diagnostics.md#aborted-runs).

The JSON report's `exit_reason` field (`unaccepted_survivors`,
`worker_errors`, `no_kills_observed`, `clean`, `empty_plan`, and for a
stopped run `interrupted` or `memory_ceiling`) is independent of the `--fail-at` gate. `complete` is
`false` only for a stopped run. A `--since` or `--subject` run that
plans zero mutants skips the baseline, prints the usual count block with
every status at `0` and no `Mutation score:` line (JSON: `score` is `null`,
`exit_reason` is `empty_plan`), then warns with the cause and exits `1`
unless `--allow-empty` is given. The count block is printed on every run,
whatever the exit code, so log-scraping never has to handle a missing block.
`--allow-empty` forgives the empty plan only when the `--since` diff changed
no code in a candidate source file; see [Empty plans in CI](#empty-plans-in-ci).

When survivors exist, the summary also prints a per-operator table showing
how often each operator's mutants survive, to help spot likely-equivalent
mutant patterns.

## How it works, compactly

1. **Subject discovery**: a Prism visitor finds every method (`def`) in
   your target files.
2. **Source-span edits**: each operator emits byte-range text edits
   against the original file, not a rewritten AST. Every mutant is
   re-parsed with Prism and discarded (`invalid`) if the edit produced
   something that doesn't parse. No unparser is ever built or maintained.
3. **Coverage-mapped test selection**: one instrumented baseline run maps
   every source line to the examples that cover it. Incremental runs
   refresh only what changed instead of re-running the whole suite.
4. **Fork-per-mutant kill runs**: the parent preloads your app and spec
   helper once. Each mutant is inserted and exercised in its own fork
   against just its covering examples, so results can't bleed state
   between mutants.

Full architecture, including the coverage-cache format, the fork pipeline,
the serial lane for browser specs, timeout budgets, and every status, is in
**[`docs/guides/how-it-works.md`](docs/guides/how-it-works.md)**.

## Usage

```bash
active_mutator                          # mutate app/ and lib/, full run
active_mutator app/models               # scope by path (directory)
active_mutator app/models/document.rb   # scope to a single file
active_mutator --changed                # uncommitted work only (dev loop)
active_mutator --since origin/main      # PR scope (CI)
active_mutator --subject 'Foo::Bar#baz' # one method
active_mutator --exclude 'lib/generated' # skip a subtree (repeatable)
```

`--subject` also takes broader expressions: `Foo::Bar` (all methods of
that constant), `Foo::Bar*` (raw name prefix — matches `Foo::Bar::Qux`
and also `Foo::Barn`), `Foo::Bar#*` (instance
methods only), `Foo::Bar.*` (singleton methods only).

`--exclude PAT` is a glob relative to the project root, applied during
subject discovery, and gitignore-like: `lib/generated`, `lib/generated/`,
and `lib/generated/**` all exclude the whole subtree. File globs like
`**/legacy/*` work too.

Skip a single method by putting `# active_mutator:skip` on the line above
its `def`:

```ruby
# active_mutator:skip
def legacy_delegator
  target.call
end
```

Statuses: `killed` (test failed, this is good), `survived` (test gap),
`timeout` (counts as detected), `uncovered` (no covering example, this is
coverage debt), `accepted` (known-equivalent, see ledger), `error`,
`invalid` (discarded).
Exit code is 1 if unaccepted survivors or errors exist (or, with `--fail-at`,
if total score is below the threshold; with `--fail-at-covered`, if covered score
is below it). Mistyped positional paths (a file that doesn't exist, or a non-`.rb` file) are an error (exit 2) instead of a
vacuous green run.

Total score = (killed + timeout) / (killed + timeout + survived + uncovered + error).
Covered score = (killed + timeout) / (killed + timeout + survived + error).

## The dev loop

TDD until green, then verify the tests constrain the behavior:

```bash
bundle exec active_mutator --changed --format json
```

Kill survivors by writing the missing tests. For genuine equivalent mutants:

```bash
bundle exec active_mutator --changed --accept-survivors   # records to ledger
git add .active_mutator_accepted.json                     # committed state
```

Acceptance takes effect on the next run. The accepting run still exits 1.
Scoped accepting runs (`--changed`, `--subject`, path args) are safe: the
ledger only prunes entries in files fully scanned by non-narrowed runs, so
out-of-scope acceptances are never dropped.
Agent workflow: see [`docs/skills/mutation-check.md`](docs/skills/mutation-check.md).

## Reports

`--format stryker-json` writes `.active_mutator/mutation-report.json` in the
Stryker [mutation-testing-report-schema](https://github.com/stryker-mutator/mutation-testing-elements)
v2 format. Open it in the
[Stryker report viewer](https://microsoft.github.io/mutation-testing-elements/)
for per-file mutant maps with inline diffs, filterable by status.

`--format github` prints one `::warning` annotation per surviving mutant, so
survivors show inline on the PR diff. Pairs with the CI recipe:

    bundle exec active_mutator --since origin/main --format github

`--format markdown` writes a PR-comment-ready summary with total and covered
scores, counts, survivors and uncovered mutants grouped by repo-relative file
with `-` / `+` diffs, hidden `<!-- active_mutator:<id> -->` state markers, and
a `<details>` fold after `--markdown-per-file` entries (default `7`).

## CI recipe

- Per-PR: `active_mutator --since origin/main --format github` (minutes;
  survivors annotate the PR diff). `--since REF` compares against
  `git merge-base REF HEAD` (plus uncommitted and untracked changes), so base
  branch commits merged after the branch was cut don't pollute the diff; use
  `fetch-depth: 0` in CI when checking out a PR branch directly instead of a
  merge commit, or pass `--since-exact REF` for the direct two-dot diff.
- Nightly: `active_mutator --force-baseline` (full run; also recovers the
  residual blind spot — constant-reference detection handles the common
  newly-covering-example case since 0.2). Add `--audit-tests` to also list
  tests that never kill a mutant (below).

Active Mutator saves the last verified killing example for each subject in
`.active_mutator/killers.json`. When that example still covers a mutant, its
group runs first. The file survives `--force-baseline` and can be restored
alongside the coverage cache in CI.

### Incremental runs

Run `bundle exec active_mutator --incremental` to save killed and surviving
verdicts per context hash in `.active_mutator/verdicts/<context>.json`. Restore
`.active_mutator/verdicts` with the coverage cache in CI. Each subsequent
incremental run refreshes coverage before checking the mutant's source file,
edit, covering example IDs, covering spec files, and application files the
covering examples executed during baseline. Class-body mutants also check the
broader set used for escalation. Changes to the gem, Ruby, operators, or shared
test setup write to a new context file so other branches keep their verdicts.
Shared setup includes RSpec options, required setup files, Rails schema files,
and data and support files under the configured spec paths. RSpec's example
status file is excluded when the suite does not use it to select examples.
Plain and incremental runs share the coverage cache. A different absolute checkout
path rebuilds coverage before checking verdicts.

Merge stores written by parallel CI matrix jobs into a single directory or file:

    bundle exec active_mutator verdicts merge .active_mutator/verdicts job-1/ job-2/

For matching keys, `merge` keeps one entry when signatures match and keeps the
newer entry (`updated_at`) when signatures differ. Prune entries for deleted
files, stale contexts, and aged entries (default: no age limit):

    bundle exec active_mutator verdicts prune --older-than 30d

Example GitHub Actions matrix recipe (run matrix jobs against the restored cache,
upload per-job verdict directories, then merge, prune, and save the cache):

```yaml
jobs:
  mutate:
    strategy:
      matrix:
        shard: [0, 1, 2, 3]
    steps:
      - uses: actions/checkout@v4
      - uses: actions/cache/restore@v4
        with:
          path: .active_mutator
          key: mutator-${{ hashFiles('Gemfile.lock') }}-${{ github.ref_name }}
          restore-keys: mutator-${{ hashFiles('Gemfile.lock') }}-
      - run: bundle exec active_mutator --incremental ...
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: verdicts-${{ matrix.shard }}
          path: .active_mutator/verdicts

  merge-verdicts:
    needs: mutate
    if: always()
    steps:
      - uses: actions/checkout@v4
      - uses: actions/download-artifact@v4
        with:
          pattern: verdicts-*
          path: incoming-verdicts
      - run: |
          bundle exec active_mutator verdicts merge .active_mutator/verdicts incoming-verdicts/verdicts-*
          bundle exec active_mutator verdicts prune --older-than 30d
      - uses: actions/cache/save@v4
        with:
          path: .active_mutator
          key: mutator-${{ hashFiles('Gemfile.lock') }}-${{ github.ref_name }}-${{ github.run_id }}
```

Timeouts, errors, and skipped mutants run again (timeouts and errors are not
cached and count against the cap budget on subsequent runs). Coverage and
accepted mutants are evaluated from the current plan. The summary counts
carried verdicts, and `--format json` marks them with `"carried": true`.
Mutant caps (`--max-mutants`, `--max-per-file`, `--max-per-line`) apply only to
mutants that still need running after reused verdicts and pre-resolved mutants
are set aside, so re-running a capped `--incremental` command resumes the
remaining mutants while still reporting carried verdicts; resuming a capped
range requires `--incremental` (a `--force-baseline` run without
`--incremental` neither reuses nor saves verdicts, so pass both flags together
to rebuild coverage while keeping verdict reuse). `--format json` reports the
number of mutants left out in `"capped"` (`0` when uncapped) and per-file
counts in `"capped_files"`. Because `"planned"` includes carried verdicts,
callers should check `"capped" > 0` rather than comparing `"planned"` to
`--max-mutants`. Aborted `--incremental` runs (`SIGTERM`, `SIGINT`,
`--max-rss`) save finalized verdicts completed before the abort without pruning
untouched entries (excluding un-escalated class-body survivors if Phase 2 has
not finished). After a setup change (`Gemfile.lock`, `db/schema.rb`, etc.)
starts a new context file, prior `<context>.json` files in
`.active_mutator/verdicts/` steer capped `--incremental` runs toward mutants
with no stored verdict (and then oldest `updated_at`) first.

An unscoped `--incremental --audit-tests` run uses cached audit evidence and runs
any remaining checks. Baseline coverage misses dependencies used only during
mutation and code Ruby cannot attribute to an example. Keep a fresh run as your
merge gate, and add `--force-baseline` when changes can affect coverage. A forced baseline
refresh can be combined with `--incremental` to rebuild coverage and still reuse
verdicts whose inputs match.

### Tests with no kills observed

A test can run a method, pass, and check nothing: a missing `expect`, or a
matcher too loose to fail. Mutation scores don't show it, because another
test kills the same mutants. `--audit-tests` finds these tests.

After a full run, each killed mutant runs once more against the covering
tests that were never seen to kill anything, with fail-fast off. A test is
cleared the first time it kills a mutant, so good tests drop out after a
fork or two. A test that passes against every killed mutant it covers is
listed under "Tests with no kills observed", with its location and how many
killed mutants it covers. "No kills observed" is a lead, not a verdict: the
test may guard behavior no mutant touched.

    bundle exec active_mutator --force-baseline --audit-tests

- It runs only on a full run. `--since`, `--changed`, `--subject`,
  `--max-mutants`, or path arguments print a warning and skip it.
- It judges tests by method-level mutants only. Tests that cover only
  survivors, or only skipped, timed-out, or errored mutants, are counted as
  not judged, and so is a test with any fork that didn't finish
  cleanly. Pending and skipped examples never count. Accepted mutants are
  never run, so a test that covers only those isn't listed at all.
- It doesn't change the exit code unless you pass `--fail-on-no-kills`,
  which turns on the audit and exits `1` if it flags any untagged test
  (JSON `exit_reason`: `no_kills_observed`, unless survivors or worker
  errors come first). Use it once the list is clean
  or tagged, not as a first gate. The JSON report gets a `test_audit` key
  (`null` without the flag); the Stryker report doesn't carry it.
- The cost is one extra fork per killed mutant at most, and often far
  fewer, since cleared tests drop out.

Most flags are fine to keep: a happy-path test whose siblings already kill
the same mutants, or a guard no mutant can break. Tag those so the audit
stops listing them:

```ruby
it "returns nil for a blank name", active_mutator: :no_kill_ok do
  expect(parse("")).to be_nil
end
```

The tag works on a `describe` or `context` too, since RSpec passes group
metadata down to its examples. A tagged test is counted as ignored instead
of flagged. The audit stops scheduling it after observing the tag in a fork.
A cached tag can skip carried work, and a fresh mutant can still be checked
against that example. Any observed kill clears the test.

### Empty plans in CI

A `--since` PR run that plans zero mutants skips the baseline, prints the
zero-count block, and exits `1`. Pass `--allow-empty` to let it decide for
itself whether that emptiness is fine:

- **Exit 0** when the diff contains no candidate file. A candidate is a
  changed or untracked `.rb` file inside the scanned paths (positional args
  or the default `app`/`lib`), not under a spec path, and not matching an
  `--exclude` pattern. Docs-only, spec-only, and excluded-path PRs pass.
- **Exit 0** with `--no-class-level` when every changed line in the
  candidate files falls inside class-body code that flag dropped. The
  warning names `--no-class-level` as the reason.
- **Exit 0** when the only changes in the candidate files are comments or
  blank lines, added or deleted. A magic comment such as
  `# frozen_string_literal: true` counts as code, and so does a file that
  fails to parse.
- **Exit 0** when a file only lost code and no method spans the spot, e.g.
  a whole method was removed. A deletion inside a method makes `--since`
  mutate that method, like any other edit to it, so it never reaches this
  rule unless the method has nothing left to mutate.
- **Exit 1** otherwise. A candidate file's code changed but produced no
  mutants, and the warning lists the file(s).
- With `--subject` and no `--since` there is no diff to judge, so
  `--allow-empty` exits `0` unconditionally.

`--changed` follows the same rule, and an untracked candidate `.rb` file
counts as a candidate. This replaces the repo-side log-scraping script some
projects used to tell a docs-only PR from a broken `--since` range.

## Flags

| Flag | Default | Meaning |
|---|---|---|
| `--jobs N` | half the cores | fork-pool width |
| `--changed` | none | mutate uncommitted + untracked work |
| `--since REF` | none | mutate methods changed since REF (from merge base with `HEAD`) |
| `--since-exact REF` | none | mutate methods changed directly against REF (two-dot diff) |
| `--subject EXPR` | none | subject expression, e.g. `Foo#bar`, `Foo::Bar`, `Foo::Bar*`, `Foo#*`, `Foo.*` |
| `--exclude PAT` | none | skip files matching glob during subject discovery (repeatable, gitignore-like) |
| `--max-mutants N` | none | deterministic round-robin sample of N mutants across files (uses `--seed`) |
| `--max-per-file N` | none | cap mutants per file with a seeded deterministic pick |
| `--max-per-line N` | none | cap mutants per source line with a seeded deterministic pick |
| `--seed N` | `0` | seed for deterministic selection when caps drop mutants |
| `--debug-plan` | off | print planned mutants as JSON and exit without running |
| `--allow-empty` | off | forgive an empty `--since`/`--subject` plan, but only when the `--since` diff changed no code in a candidate source file (default: warn and exit 1) |
| `--format terminal\|json\|stryker-json\|github\|markdown` | terminal | report format |
| `--markdown-per-file N` | `7` | max survivors/uncovered shown inline per file in `--format markdown` before folding into `<details>` |
| `--accept-survivors` | off | record survivors to the acceptance ledger |
| `--incremental` | off | carry verified verdicts for unchanged mutants |
| `--force-baseline` | off | ignore cached coverage map |
| `--audit-tests` | off | after a full run, list tests that cover killed mutants but never kill one (see [Tests with no kills observed](#tests-with-no-kills-observed)) |
| `--fail-on-no-kills` | off | turns on `--audit-tests` and exits `1` if it flags any test |
| `--preload-helper FILE` / `--no-preload-helper` | auto-detect | parent spec-helper preload |
| `--serial-pattern PAT` | `spec/system/`, `spec/features/` | covering-path prefixes forced serial |
| `--spec-path DIR` | `spec/` | where spec files live, relative to the project root (repeatable; the first use replaces the default `spec/`), e.g. `--spec-path engines/billing/spec --spec-path spec` |
| `--browser-boot-seconds S` | 15 | serial-lane timeout bump |
| `--timeout-factor F` / `--timeout-floor S` | 8 / 10 | mutation timeout budget |
| `--[no-]adaptive-timeout` | on | scale timeout budgets from observed worker wall times (median utilization, grow-only, clamped 1x–4x; `--timeout-factor`/`--timeout-floor` set the starting budget) |
| `--require FILE` | none | preload files (repeatable) |
| `--operator FILE` | none | load a custom operator file before analysis (repeatable) |
| `--[no-]class-level` | on | mutate class-level code (macros, constants, DSL/scope lambdas) via class-body subjects |
| `--diagnostics` | off | print timestamped phase, mutant, and memory lines to stderr, for finding out where a CI run died (see [Run diagnostics](docs/guides/diagnostics.md)) |
| `--events FILE` | none | write the same events as NDJSON, one object per line, flushed as they happen |
| `--sample-interval S` | 5 | seconds between memory samples with `--diagnostics`, `--events`, or `--max-rss` |
| `--max-rss SIZE` | none | stop the run and exit 3 when the gem's total memory reaches SIZE (`6G`, `6144M`, or plain MB); warns once at 90% |
| `--fail-at SCORE` | none (strict) | exit 0 if total score >= SCORE even with misses (`0` = report-only) |
| `--fail-at-covered SCORE` | none (strict) | exit 0 if covered score >= SCORE (ignores `uncovered` mutants) |

`--spec-path` tells active_mutator where spec files live (coverage
classification, digests, escalation); RSpec's own discovery is still the
project's job — a project with specs under `test/` also needs
`--default-path test` in its `.rspec`. The serial-lane defaults stay
`spec/system/` and `spec/features/` regardless of `--spec-path`; a
custom spec root with browser specs should set `--serial-pattern`
(e.g. `--serial-pattern test/system/`) itself.

`--debug-plan` prints the planned mutant list as one JSON document
(`{"planned": [...], "pre_resolved": {...}}`) and exits without running
anything. A coverage baseline is still built or loaded, since timeouts
and covering examples come from it.

Every active_mutator process sets `ENV["ACTIVE_MUTATOR"] = "1"`. Use it to
guard SimpleCov or other tooling in your spec helper:

```ruby
SimpleCov.start "rails" unless ENV["ACTIVE_MUTATOR"]
```

## Configuration file

Put team-wide settings in `.active_mutator.yml` at the project root; CLI
flags override file values (`--require` and `--exclude` add to the file's
lists; the first `--serial-pattern` replaces them). Recognized keys:
`jobs`, `format`, `markdown_per_file` (integer, default `7`), `max_mutants`,
`max_per_file`, `max_per_line`, `seed` (integer, default `0`), `timeout_factor`, `timeout_floor`,
`browser_boot_seconds`, `fail_at`, `fail_at_covered`, `exclude`, `serial_patterns`,
`spec_paths` (where spec files live, relative to the project root;
replaces the default `spec`),
`requires`, `operators` (custom operator files, loaded before analysis; see
[Custom operators](docs/guides/custom-operators.md)),
`preload_helper` (a path, or `false` to skip preload),
`adaptive_timeout` (`true`/`false`),
`class_level` (`true`/`false`, default `true` — mutate class-level code),
`class_level_closure_cap` (integer, default `10` — max constants a
class-body mutant may reload before it is `skipped`),
`diagnostics` (`true`/`false`, default `false`),
`events_file` (a path), `sample_interval` (seconds, default `5`),
`max_rss` (a size like `6G`, `6144M`, or plain MB),
`skip` (opt-in AST suppression rules: `logging`, `memo_guard`, `visibility`,
`empty_guard`, `message_string`),
`ignore` (`operators:` and `subjects:` patterns to skip before mutating).
Unknown keys and wrong types are errors, not silent no-ops.

Suppressed mutants are matched on the AST before splicing/re-parsing (costing
nothing) and reported as `skipped` with their rule name. All `skip:` rules are
off by default: `message_string` can hide user-visible copy bugs, and
`empty_guard` can hide guards that exist only to skip a database query.

```yaml
# .active_mutator.yml
jobs: 4
exclude:
  - lib/generated
serial_patterns:
  - spec/system/
spec_paths:
  - engines/billing/spec
  - spec
fail_at: 90   # legacy suite: gate on score instead of zero-survivors
skip:
  - logging
  - memo_guard
  - visibility
  - empty_guard
  - message_string
ignore:
  operators: [literal]
  subjects: ["*Helper#*_label"]
```

## Class-level mutation

Class-level code — macros (`validates`, `scope`, `has_many`), constants,
and DSL/scope lambdas — IS mutated. Each Zeitwerk-shaped file gets a
`… (class body)` subject alongside its method subjects, and the same
operator set runs over its class-level statements. Because re-running a
macro *accumulates* rather than replaces (calling `validates` twice adds a
second validator), a class-body mutant can't be inserted with `class_eval`
the way a `def` mutant is. Instead active_mutator removes the target
constant and re-evaluates the whole mutated file, reloading anything
attached to it (includers, subclasses, extenders) in dependency order. See
[`docs/guides/how-it-works.md`](docs/guides/how-it-works.md) for the full
closure-reload pipeline.

Disable it with `--no-class-level` (or `class_level: false` in the config
file). A class-body mutant whose closure can't be reloaded faithfully — the
closure exceeds `class_level_closure_cap` (default `10`), the constant was
reopened elsewhere, or an attacher is anonymous/native — is reported
`skipped` (progress char `-`): listed but **not counted in the score**,
because a mutant we can't insert faithfully must not be called survived or
killed.

## Known limits

Method bodies **and** Zeitwerk-shaped class bodies are mutated; the
remaining limits are:

- **Class-body mutation requires a Zeitwerk-shaped file** — exactly one
  top-level class/module per file. Multi-constant files and core-class
  monkey-patches/reopens are not class-body-mutated (issue #32). Their
  method bodies still are.
- **Most code inside blocks is not mutated.** `ActiveSupport::Concern` DSL
  blocks (`included`/`prepended`/`class_methods do … end`) ARE mutated — their
  bodies re-run as class-level code in the includer (issue #31). Every other
  block (`has_many :x do … end` and any `do … end`/`{ … }` body) is pruned to
  avoid false survivors from mutating code whose run-time context is unknown.
- **Constants captured by value go stale.** A reference that holds the
  target *by value* rather than by ancestry — an alias (`ALIAS = SomeClass`),
  a registry the class was pushed into, a memoized instance, a class
  variable captured at load — keeps pointing at the pre-reload object after
  the closure reload. Such stale references can produce false survivors.
- **Whole-file re-eval re-runs class-body side effects.** The reload
  re-evaluates the target and every attacher's class body, so non-idempotent
  load-time side effects (global self-registration, descendant tracking) run
  twice — which can double or mask a count a spec asserts on.
- **`refine`-based modules are not discovered or reloaded.** Refinements
  are anonymous and don't appear in normal `ancestors`.
- **RSpec only.** Test selection, worker setup, and the world-group filter
  are all RSpec-API-shaped.
- **Method-body scope details:** plain heredoc bodies ARE mutated (emptied);
  interpolated heredocs are skipped. `class << self` bodies are mutated as
  singleton subjects (`class << obj` and top-level `class << self` are
  skipped). Nested defs mutate as part of the enclosing method's body — they
  get no subject of their own (a directly-inserted mutant would be reverted
  whenever the outer method re-runs the `def`).
- **The incremental baseline's residual blind spot:** constant-reference
  detection handles the common case since 0.2; a few residual cases (pure
  indirection, partially-covering files, leaf-only or wrapper-only
  references, `class ::Foo`, `Data.define`/`Struct.new` value objects) are
  caught by nightly `--force-baseline`.

## Guides

- [What is mutation testing?](docs/guides/what-is-mutation-testing.md):
  the concepts. Kill/survive, score, equivalent mutants, further reading.
- [How it works](docs/guides/how-it-works.md): architecture. Subject
  discovery, source-span edits, the coverage map, the fork pipeline, and
  honest limits.
- [Operator reference](docs/guides/operators.md): every mutation
  active_mutator can generate, with before/after examples and what a
  survivor of each one means.
- [Run diagnostics](docs/guides/diagnostics.md): `--diagnostics`,
  `--events`, and `--max-rss`. Find the phase and mutants a dying CI run
  was in, stop a run before it runs out of memory, and the `--events`
  NDJSON schema.
- [Custom operators](docs/guides/custom-operators.md): write and load your
  own mutation operators with `--operator` / the `operators:` config key.
- [Mutation-check skill](docs/skills/mutation-check.md): the agent-facing
  workflow. Run, read survivors, strengthen tests, or accept with a reason.

## Contributing

Issues and pull requests welcome. Run `bundle exec rspec` before sending a
change. Also run `bundle exec active_mutator --changed` on your own diff
before sending a change that touches `lib/`. This is a good idea for the
same reason you'd want it run on any other codebase.

If a run dies with `baseline suite failed` and a `LoadError` mentioning
`bundler-2.x/lib/gems/bundler-2.x/exe/bundle`, your Ruby manager (seen with
mise) breaks nested `bundle exec`: the baseline shells out to `bundle exec
rspec`, and bundler's exported `RUBYLIB` makes the inner binstub resolve the
wrong path. Skip the outer bundler instead:

```sh
ruby -Ilib exe/active_mutator lib --since origin/main   # same as the CI mutation job
```

The `:e2e` specs nest `bundle exec` on their own inside the fixture project,
so on such a machine they fail either way; rely on the CI `e2e` job for those.

## License

[MIT](LICENSE).
