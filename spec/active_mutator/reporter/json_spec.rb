require "json"
require "stringio"

RSpec.describe ActiveMutator::Reporter::Json do
  let(:out) { StringIO.new }
  subject(:reporter) { described_class.new(out: out) }

  it "keeps relative_path private" do
    expect(reporter).not_to respond_to(:relative_path)
  end

  it "emits machine-readable results with stable id, operator, and repo-relative path" do
    subject_ = ActiveMutator::Subject.new(
      name: "Calculator#discount", file: "/home/runner/work/app/lib/calculator.rb",
      byte_range: 0...1, line_range: 10..13, constant_scope: "Calculator", kind: :instance
    )
    mutation = ActiveMutator::Mutation.new(
      subject: subject_,
      edit: ActiveMutator::Edit.new(range: 5...6, replacement: "<=", description: "replace `<` with `<=`",
                                    operator: "ConditionalBoundary"),
      original_snippet: "<", line: 11,
      mutated_file_source: "", mutated_def_source: "", mutated_def_line: 10
    )
    result = ActiveMutator::Result.new(mutation: mutation, status: :survived, details: nil)
    json_with_root = described_class.new(root: "/home/runner/work/app/", out: out)
    json_with_root.on_result(result) # must be a no-op, not crash
    json_with_root.summary([result], invalid_count: 1)

    data = JSON.parse(out.string)
    expected_fp = ActiveMutator::Fingerprint.for_mutations([mutation], root: "/home/runner/work/app").fetch(mutation)
    expect(data["score"]).to eq(0.0)
    expect(data["score_total"]).to eq(0.0)
    expect(data["score_covered"]).to eq(0.0)
    expect(data["score_statuses"]).to eq(
      "detected" => %w[killed timeout],
      "total" => %w[killed timeout survived uncovered error],
      "covered" => %w[killed timeout survived error],
      "excluded" => %w[accepted skipped]
    )
    expect(data["counts"]).to eq(
      "killed" => 0, "survived" => 1, "timeout" => 0, "error" => 0, "uncovered" => 0, "accepted" => 0, "skipped" => 0
    )
    expect(data["invalid"]).to eq(1)
    expect(data["results"].first).to include(
      "id" => expected_fp.id,
      "operator" => "ConditionalBoundary",
      "subject" => "Calculator#discount",
      "status" => "survived",
      "description" => "replace `<` with `<=`",
      "file" => "/home/runner/work/app/lib/calculator.rb",
      "path" => "lib/calculator.rb",
      "line" => 11,
      "original" => "<",
      "replacement" => "<=",
      "details" => nil,
      "rule" => nil,
      "killed_by" => []
    )
    expect(data["exit_reason"]).to eq("unaccepted_survivors")
  end

  it "includes rule on skipped mutant entries in JSON" do
    res = result_with(:skipped, "logging").with(rule: "logging")
    reporter.summary([res], invalid_count: 0)
    entry = JSON.parse(out.string).fetch("results").first
    expect(entry).to include("status" => "skipped", "rule" => "logging")
  end

  it "uses precomputed fingerprints when injected and falls back to file when root is nil" do
    res = result_with(:survived, nil)
    fp = ActiveMutator::Fingerprint.new(
      file: "lib/calculator.rb", subject: "Calculator#discount", description: "d",
      original_snippet: "<", ordinal: 3
    )
    injected = described_class.new(out: out, fingerprints: { res.mutation => fp })
    injected.summary([res], invalid_count: 0)
    expect(JSON.parse(out.string).fetch("results").first["id"]).to eq(fp.id)

    out.truncate(0)
    out.rewind
    reporter.fingerprints = { res.mutation => fp }
    reporter.summary([res], invalid_count: 0)
    entry = JSON.parse(out.string).fetch("results").first
    expect(entry["id"]).to eq(fp.id)
    expect(entry["path"]).to eq("lib/calculator.rb")
  end

  it "lists the examples that killed each mutant" do
    edit = ActiveMutator::Edit.new(range: 0...1, replacement: "y", description: "d", operator: "CallSwap")
    subject_ = ActiveMutator::Subject.new(name: "Foo#a", file: "foo.rb", byte_range: 0...10,
                                          line_range: 1..2, constant_scope: ["Foo"], kind: :instance)
    mutation = ActiveMutator::Mutation.new(subject: subject_, edit: edit, original_snippet: "x",
                                           line: 1, mutated_file_source: "", mutated_def_source: "",
                                           mutated_def_line: 1)
    killers = %w[./spec/foo_spec.rb[1:1] ./spec/foo_spec.rb[1:3]]
    reporter.summary([ActiveMutator::Result.new(mutation: mutation, status: :killed, details: nil, killed_by: killers)],
                     invalid_count: 0)
    expect(JSON.parse(out.string)["results"].first["killed_by"]).to eq(killers)
  end

  it "includes per-operator stats in the summary" do
    edit = ActiveMutator::Edit.new(range: 0...1, replacement: "y", description: "d", operator: "CallSwap")
    subject_ = ActiveMutator::Subject.new(name: "Foo#a", file: "foo.rb", byte_range: 0...10,
                                          line_range: 1..2, constant_scope: ["Foo"], kind: :instance)
    mutation = ActiveMutator::Mutation.new(subject: subject_, edit: edit, original_snippet: "x",
                                           line: 1, mutated_file_source: "", mutated_def_source: "",
                                           mutated_def_line: 1)
    results = [ActiveMutator::Result.new(mutation: mutation, status: :killed, details: nil)]
    reporter.summary(results, invalid_count: 0)
    parsed = JSON.parse(out.string)
    expect(parsed["operators"]).to be_a(Hash)
    expect(parsed["operators"].values).to all(include("killed", "survived", "equivalent_rate"))
  end

  it "reports the total dropped count and per-file dropped counts when cap_report is provided" do
    res = result_with(:survived, nil)
    cap = ActiveMutator::MutantCap::Result.new(
      mutations: [res.mutation],
      dropped_by_file: { "lib/calculator.rb" => { "max_per_line" => 2, "max_per_file" => 1, "max_mutants" => 0 } }
    )
    capped_json = described_class.new(out: out, cap_report: cap)
    capped_json.summary([res], invalid_count: 0)
    data = JSON.parse(out.string)
    expect(data["capped"]).to eq(3)
    expect(data["capped_files"]).to eq(
      "lib/calculator.rb" => { "max_per_line" => 2, "max_per_file" => 1, "max_mutants" => 0 }
    )
  end

  it "reports exit_reason clean when nothing survives" do
    reporter.summary([], invalid_count: 0)
    expect(JSON.parse(out.string)["exit_reason"]).to eq("clean")
  end

  it "emits the normal object with a null score and exit_reason empty_plan for an empty plan" do
    reporter.summary([], invalid_count: 0, empty_plan: true)
    data = JSON.parse(out.string)
    expect(data).to eq(
      "complete" => true,
      "score" => nil,
      "score_total" => nil,
      "score_covered" => nil,
      "score_statuses" => {
        "detected" => %w[killed timeout],
        "total" => %w[killed timeout survived uncovered error],
        "covered" => %w[killed timeout survived error],
        "excluded" => %w[accepted skipped]
      },
      "counts" => { "killed" => 0, "survived" => 0, "timeout" => 0, "error" => 0,
                    "uncovered" => 0, "accepted" => 0, "skipped" => 0 },
      "carried" => 0,
      "invalid" => 0,
      "operators" => {},
      "results" => [],
      "capped" => 0,
      "capped_files" => {},
      "in_flight" => [],
      "planned" => 0,
      "exit_reason" => "empty_plan",
      "test_audit" => nil
    )
  end

  describe "an aborted run" do
    let(:in_flight) do
      [{ seq: 3, pid: 42, subject: "Foo#bar", file: "/app/foo.rb", line: 10, description: "replace > with >=" }]
    end

    it "is marked incomplete, with the in-flight mutants, the plan size, and a partial score" do
      results = [result_with(:killed, nil), result_with(:survived, nil)]
      reporter.summary(results, invalid_count: 0, aborted: { reason: :sigterm, in_flight: in_flight, planned: 9 })
      data = JSON.parse(out.string)

      expect(data).to include("complete" => false, "score" => 0.5, "planned" => 9, "exit_reason" => "interrupted")
      expect(data["in_flight"]).to eq([{ "seq" => 3, "pid" => 42, "subject" => "Foo#bar", "file" => "/app/foo.rb",
                                         "line" => 10, "description" => "replace > with >=" }])
      expect(data["results"].size).to eq(2)
    end

    it "reports interrupted for SIGINT and memory_ceiling for the ceiling, with no score when nothing finished" do
      reporter.summary([], invalid_count: 0, aborted: { reason: :sigint, in_flight: [], planned: nil })
      expect(JSON.parse(out.string)).to include("exit_reason" => "interrupted", "score" => nil, "planned" => nil)
      out.truncate(0)
      out.rewind
      reporter.summary([result_with(:survived, nil)], invalid_count: 0,
                       aborted: { reason: :memory_ceiling, in_flight: [], planned: 1 })
      expect(JSON.parse(out.string)).to include("exit_reason" => "memory_ceiling", "score" => 0.0)
    end
  end

  it "reports each mutant's worker seconds and peak memory, and the plan size on a finished run" do
    timed = result_with(:killed, nil).with(seconds: 1.25, peak_rss_kb: 812_000)
    reporter.summary([timed, result_with(:uncovered, nil)], invalid_count: 0)
    data = JSON.parse(out.string)

    expect(data["results"].map { |r| r.slice("seconds", "peak_rss_kb") })
      .to eq([{ "seconds" => 1.25, "peak_rss_kb" => 812_000 }, { "seconds" => nil, "peak_rss_kb" => nil }])
    expect(data).to include("complete" => true, "planned" => 2, "in_flight" => [])
  end

  it "keeps null scores when empty_plan is false and no scoreable mutants ran" do
    reporter.summary([], invalid_count: 0, empty_plan: false)
    data = JSON.parse(out.string)
    expect(data["score"]).to be_nil
    expect(data["score_total"]).to be_nil
    expect(data["score_covered"]).to be_nil
    expect(data["exit_reason"]).to eq("clean")
  end

  it "reports score_total (counting uncovered) and score_covered (excluding uncovered)" do
    results = Array.new(34) { result_with(:killed, nil) } +
              [result_with(:survived, nil)] +
              Array.new(4) { result_with(:uncovered, nil) }
    reporter.summary(results, invalid_count: 0)
    data = JSON.parse(out.string)
    expect(data["score"]).to be_within(0.0001).of(34.0 / 39)
    expect(data["score_total"]).to eq(data["score"])
    expect(data["score_covered"]).to be_within(0.0001).of(34.0 / 35)

    out.truncate(0)
    out.rewind
    reporter.summary(Array.new(5) { result_with(:uncovered, nil) }, invalid_count: 0)
    uncovered_only = JSON.parse(out.string)
    expect(uncovered_only["score_total"]).to eq(0.0)
    expect(uncovered_only["score_covered"]).to be_nil
  end

  def result_with(status, details)
    subject_ = ActiveMutator::Subject.new(
      name: "Calculator#discount", file: "lib/calculator.rb",
      byte_range: 0...1, line_range: 10..13, constant_scope: "Calculator", kind: :instance
    )
    mutation = ActiveMutator::Mutation.new(
      subject: subject_,
      edit: ActiveMutator::Edit.new(range: 5...6, replacement: "<=", description: "d"),
      original_snippet: "<", line: 11,
      mutated_file_source: "", mutated_def_source: "", mutated_def_line: 10
    )
    ActiveMutator::Result.new(mutation: mutation, status: status, details: details)
  end

  it "reports exit_reason worker_errors when mutants errored and none survived" do
    reporter.summary([result_with(:error, "boom")], invalid_count: 0)
    data = JSON.parse(out.string)
    expect(data["exit_reason"]).to eq("worker_errors")
    expect(data["score"]).to eq(0.0)
  end

  it "reports exit_reason clean when mutants only timed out (a timeout is a detection)" do
    reporter.summary([result_with(:timeout, "timed out after 1.0s (budget 0.5s)")], invalid_count: 0)
    data = JSON.parse(out.string)
    expect(data["exit_reason"]).to eq("clean")
    expect(data["score"]).to eq(1.0)
  end

  it "ranks survivors over errors in exit_reason" do
    reporter.summary([result_with(:survived, nil), result_with(:error, "boom")], invalid_count: 0)
    expect(JSON.parse(out.string)["exit_reason"]).to eq("unaccepted_survivors")
  end

  describe "the test_audit key" do
    let(:report) do
      ActiveMutator::TestAudit::Report.new(
        flagged: [ActiveMutator::TestAudit::Flag.new(id: "./spec/a_spec.rb[1:2]", location: "./spec/a_spec.rb:7",
                                                     killable: 3)],
        cleared: 12, ignored: ["./spec/c_spec.rb[1:1]"], not_judged: ["./spec/b_spec.rb[1:1]"], kills: {},
        mutants_run: 9
      )
    end

    it "names no_kills_observed as the exit reason when the flags fail the run" do
      reporter.summary([], invalid_count: 0, test_audit: report.with(fail_on_flags: true))
      expect(JSON.parse(out.string)["exit_reason"]).to eq("no_kills_observed")
    end

    it "keeps the count-based exit reason when the flags don't fail the run, or nothing is flagged" do
      reporter.summary([], invalid_count: 0, test_audit: report)
      expect(JSON.parse(out.string)["exit_reason"]).to eq("clean")
      out.truncate(0)
      out.rewind
      reporter.summary([], invalid_count: 0, test_audit: report.with(fail_on_flags: true, flagged: []))
      expect(JSON.parse(out.string)["exit_reason"]).to eq("clean")
    end

    it "is null when the audit did not run" do
      reporter.summary([], invalid_count: 0)
      expect(JSON.parse(out.string)).to include("test_audit" => nil)
    end

    it "carries the audit report" do
      reporter.summary([], invalid_count: 0, test_audit: report)
      expect(JSON.parse(out.string)["test_audit"]).to eq(
        "mutants_run" => 9,
        "cleared" => 12,
        "no_kills_observed" => [{ "id" => "./spec/a_spec.rb[1:2]", "location" => "./spec/a_spec.rb:7",
                                  "killable_mutants" => 3, "kills" => 0 }],
        "ignored" => ["./spec/c_spec.rb[1:1]"],
        "not_judged" => ["./spec/b_spec.rb[1:1]"]
      )
    end
  end
end
