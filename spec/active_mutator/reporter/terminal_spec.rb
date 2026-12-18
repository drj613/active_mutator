require "stringio"

RSpec.describe ActiveMutator::Reporter::Terminal do
  let(:out) { StringIO.new }
  subject(:reporter) { described_class.new(out: out) }

  def mutation(description: "replace `<` with `<=`")
    subject_ = ActiveMutator::Subject.new(
      name: "Calculator#discount", file: "lib/calculator.rb",
      byte_range: 0...1, line_range: 10..13, constant_scope: "Calculator", kind: :instance
    )
    ActiveMutator::Mutation.new(
      subject: subject_,
      edit: ActiveMutator::Edit.new(range: 5...6, replacement: "<=", description: description, operator: "CallSwap"),
      original_snippet: "<", line: 11,
      mutated_file_source: "", mutated_def_source: "", mutated_def_line: 10
    )
  end

  def result(status)
    ActiveMutator::Result.new(mutation: mutation, status: status, details: nil)
  end

  it "prints one progress char per result" do
    %i[killed survived timeout error uncovered accepted].each { |s| reporter.on_result(result(s)) }
    expect(out.string).to eq(".STEUA")
  end

  it "summarizes counts, score, and survivor diffs" do
    results = [result(:killed), result(:killed), result(:timeout), result(:survived)]
    reporter.summary(results, invalid_count: 2)
    text = out.string
    expect(text).to include("killed: 2", "timeout: 1", "survived: 1", "invalid (discarded): 2")
    expect(text).to include("Mutation score: 75.0% (covered: 75.0%)") # (2+1)/(2+1+1)
    expect(text).to include("Calculator#discount", "lib/calculator.rb:11")
    expect(text).to include("replace `<` with `<=`")
    expect(text).to include("- <", "+ <=")
  end

  describe "an aborted run" do
    let(:in_flight) do
      [{ seq: 13, pid: 4242, subject: "Foo#baz", file: "app/models/foo.rb", line: 40, description: "replace > with >=" }]
    end

    it "labels the score partial, never as a finished score, and lists what was in flight" do
      results = [result(:killed), result(:killed), result(:timeout), result(:survived)]
      reporter.summary(results, invalid_count: 0, aborted: { reason: :sigterm, in_flight: in_flight, planned: 764 })
      text = out.string

      expect(text).to include("killed: 2", "survived: 1")
      expect(text).to include("invalid (discarded): 0\n\nRun aborted (SIGTERM): partial results\n" \
                              "In flight (stopped before a verdict):\n" \
                              "  #13 Foo#baz (app/models/foo.rb:40) replace > with >=\n" \
                              "Partial mutation score: 75.0% (4 of 764 mutants)\n")
      expect(text).not_to include("Mutation score:")
      expect(text).to include("Surviving mutants:") # finished survivors still print
    end

    it "names the memory ceiling, skips an empty in-flight list, and has no score when nothing finished" do
      reporter.summary([], invalid_count: 0, aborted: { reason: :memory_ceiling, in_flight: [], planned: nil })
      text = out.string

      expect(text).to include("\nRun aborted (memory ceiling): partial results\nPartial mutation score: n/a (0 mutants)\n")
      expect(text).not_to include("In flight")
    end

    it "names SIGINT" do
      reporter.summary([], invalid_count: 0, aborted: { reason: :sigint, in_flight: [], planned: 3 })
      expect(out.string).to include("Run aborted (SIGINT): partial results\nPartial mutation score: n/a (0 of 3 mutants)")
    end
  end

  it "prints every status at zero and no score line for an empty plan" do
    reporter.summary([], invalid_count: 0, empty_plan: true)
    text = out.string
    expect(text).to include("killed: 0", "survived: 0", "timeout: 0", "error: 0",
                            "uncovered: 0", "accepted: 0", "skipped: 0", "invalid (discarded): 0")
    expect(text).not_to include("Mutation score")
    expect(text.lines.map(&:chomp)).to eq(
      ["", "", "killed: 0", "survived: 0", "timeout: 0", "error: 0", "uncovered: 0",
       "accepted: 0", "skipped: 0", "invalid (discarded): 0"]
    )
  end

  it "prints n/a scores when empty_plan is false and no scoreable mutants ran" do
    reporter.summary([], invalid_count: 0, empty_plan: false)
    expect(out.string).to include("Mutation score: n/a (covered: n/a)")
  end

  it "reports both total and covered scores (total first) and n/a covered when only uncovered ran" do
    real_case = Array.new(34) { result(:killed) } + [result(:survived)] + Array.new(4) { result(:uncovered) }
    reporter.summary(real_case, invalid_count: 0)
    expect(out.string).to include("Mutation score: 87.2% (covered: 97.1%)")

    out.truncate(0)
    out.rewind
    reporter.summary(Array.new(10) { result(:killed) }, invalid_count: 0)
    expect(out.string).to include("Mutation score: 100.0% (covered: 100.0%)")

    out.truncate(0)
    out.rewind
    reporter.summary(Array.new(5) { result(:uncovered) }, invalid_count: 0)
    expect(out.string).to include("Mutation score: 0.0% (covered: n/a)")
  end

  it "prints the survivor header and entries with blank-line separators" do
    reporter.summary([result(:survived)], invalid_count: 0)
    text = out.string
    expect(text).to include("\n\nSurviving mutants:\n")
    expect(text).to include("\n\n  Calculator#discount (lib/calculator.rb:11)\n")
    expect(text).not_to include("active_mutator")
  end

  it "keeps score_ratio private on the class" do
    expect(described_class).not_to respond_to(:score_ratio)
  end

  it "counts errors as not detected and timeouts as detected in both scores, and uncovered only in total" do
    expect(described_class.score({ killed: 0, error: 7 })).to eq(0.0)
    expect(described_class.score({ killed: 0, timeout: 7 })).to eq(1.0)
    expect(described_class.score({ killed: 3, error: 1 })).to eq(0.75)
    expect(described_class.score({ killed: 3, timeout: 1 })).to eq(1.0)
    expect(described_class.score({ timeout: 3, survived: 1 })).to eq(0.75)
    expect(described_class.total_score({ survived: 1 })).to eq(0.0)
    expect(described_class.total_score({ killed: 1 })).to eq(1.0)
    expect(described_class.total_score({ killed: 1, uncovered: 1 })).to eq(0.5)
    expect(described_class.covered_score({ killed: 1, uncovered: 1 })).to eq(1.0)
    expect(described_class.total_score({ killed: 34, survived: 1, uncovered: 4 })).to be_within(0.0001).of(34.0 / 39)
    expect(described_class.covered_score({ killed: 34, survived: 1, uncovered: 4 })).to be_within(0.0001).of(34.0 / 35)
    expect(described_class.total_score({ uncovered: 5 })).to eq(0.0)
    expect(described_class.covered_score({ uncovered: 5 })).to be_nil
  end

  it "lists timed-out mutants with elapsed time and budget" do
    timed_out = result_with(:timeout, "timed out after 12.3s (budget 12.0s)")
    reporter.summary([timed_out], invalid_count: 0)
    text = out.string
    expect(text).to include("Mutation score: 100.0% (covered: 100.0%)")
    expect(text).to include("\n\nTimed-out mutants (counted as detected):\n")
    expect(text).to include("timed out after 12.3s (budget 12.0s)")
  end

  it "lists errored mutants with their details like survivors" do
    errored = result_with(:error, "worker exited without reporting; stderr tail:\n[BUG] Segmentation fault")
    reporter.summary([errored], invalid_count: 0)
    text = out.string
    expect(text).to include("Mutation score: 0.0% (covered: 0.0%)")
    expect(text).to include("\n\nErrored mutants (not detected):\n")
    expect(text).to include("\n\n  Calculator#discount (lib/calculator.rb:11)\n")
    expect(text).to include("[BUG] Segmentation fault")
  end

  it "omits the survivor, error, and timeout sections when those groups are empty" do
    reporter.summary([result(:killed)], invalid_count: 0)
    expect(out.string).not_to include("Surviving mutants", "Errored mutants", "Timed-out mutants")
  end

  it "scores an empty run as nil rather than 100%" do
    expect(described_class.score({})).to be_nil
    expect(described_class.total_score({})).to be_nil
    expect(described_class.covered_score({})).to be_nil
  end

  it "prints per-operator equivalent rates when survivors exist" do
    reporter.summary([result(:survived)], invalid_count: 0)
    expect(out.string).to include("\n\nEquivalent-rate by operator (survived / (killed + survived)):\n")
    expect(out.string).to include("CallSwap")
    expect(out.string).to match(/CallSwap\s+100\.0%\s+\(1 survived \/ 0 killed\)/)
  end

  it "omits the operator table when nothing survived" do
    reporter.summary([result(:killed)], invalid_count: 0)
    expect(out.string).not_to match(/equivalent-rate/i)
  end

  it "reports 100.0% when nothing survives" do
    reporter.summary([result(:killed)], invalid_count: 0)
    expect(out.string).to include("Mutation score: 100.0% (covered: 100.0%)")
  end

  def result_with(status, details)
    ActiveMutator::Result.new(mutation: mutation, status: status, details: details)
  end

  it "prints '-' for skipped and lists skip reasons in the summary" do
    skipped = result_with(:skipped, "reload closure (12 constants) exceeds cap (10)")
    reporter.on_result(skipped)
    reporter.summary([skipped], invalid_count: 0)
    expect(out.string).to include("-")
    expect(out.string).to include("skipped: 1")
    expect(out.string).to include("\n\nSkipped mutants (not counted in the score):\n")
    expect(out.string).to include("reload closure (12 constants) exceeds cap (10)")
  end

  it "prints per-rule counts for rule-skipped mutants sorted by count desc then name" do
    r1 = ActiveMutator::Result.new(mutation: mutation, status: :skipped, details: "logging", rule: "logging")
    r2 = ActiveMutator::Result.new(mutation: mutation, status: :skipped, details: "memo_guard", rule: "memo_guard")
    r3 = ActiveMutator::Result.new(mutation: mutation, status: :skipped, details: "empty_guard", rule: "empty_guard")
    reporter.summary([r1, r1, r2, r2, r3, r3, r3], invalid_count: 0)
    expect(out.string).to include(
      "\n\nSkipped mutants (not counted in the score):\n" \
      "  empty_guard: 3\n" \
      "  logging: 2\n" \
      "  memo_guard: 2\n"
    )
  end

  it "omits the detail annotation for survivors without details" do
    reporter.summary([result(:survived)], invalid_count: 0)
    expect(out.string).not_to include("    (")
  end

  it "excludes skipped and accepted from both total and covered scores" do
    results = [result(:killed), result_with(:skipped, "x"), result(:accepted)]
    reporter.summary(results, invalid_count: 0)
    expect(out.string).to include("Mutation score: 100.0% (covered: 100.0%)")
  end

  it "shows the escalation annotation on survivors" do
    survivor = result_with(:survived, "escalated (+3 spec files)")
    reporter.summary([survivor], invalid_count: 0)
    expect(out.string).to include("escalated (+3 spec files)")
  end

  describe "the test audit" do
    let(:report) do
      ActiveMutator::TestAudit::Report.new(
        flagged: [ActiveMutator::TestAudit::Flag.new(id: "./spec/a_spec.rb[1:2]", location: "./spec/a_spec.rb:7",
                                                     killable: 3)],
        cleared: 12, ignored: %w[./spec/c_spec.rb[1:1] ./spec/c_spec.rb[1:2]],
        not_judged: ["./spec/b_spec.rb[1:1]"], kills: {}, mutants_run: 9
      )
    end

    it "lists each test with no kills observed, then a count line" do
      reporter.summary([result(:killed)], invalid_count: 0, test_audit: report)
      expect(out.string).to end_with(<<~TEXT.prepend("\n"))

        Tests with no kills observed (they pass against mutants other tests kill):
          ./spec/a_spec.rb:7 (./spec/a_spec.rb[1:2])
            killable mutants covered: 3, kills: 0

        Test audit: 1 with no kills observed, 12 killed a mutant, 2 ignored, 1 not judged (9 audit runs)
      TEXT
    end

    it "says when the flags fail the run" do
      reporter.summary([result(:killed)], invalid_count: 0, test_audit: report.with(fail_on_flags: true))
      expect(out.string).to end_with("(9 audit runs)\n--fail-on-no-kills: failing the run\n")
    end

    it "prints only the count line when nothing was flagged" do
      reporter.summary([result(:killed)], invalid_count: 0, test_audit: report.with(flagged: []))
      expect(out.string).not_to include("Tests with no kills observed")
      expect(out.string).to end_with("\n\nTest audit: 0 with no kills observed, 12 killed a mutant, 2 ignored, 1 not judged (9 audit runs)\n")
    end

    it "prints nothing about an audit that did not run" do
      reporter.summary([result(:killed)], invalid_count: 0)
      expect(out.string).not_to include("audit")
    end
  end
end
