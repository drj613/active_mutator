require "stringio"

RSpec.describe ActiveMutator::Reporter::Markdown do
  let(:out) { StringIO.new }
  let(:root) { "/home/runner/work/app" }
  subject(:reporter) { described_class.new(root: root, out: out) }

  def build_result(status, file: "#{root}/app/models/order.rb", subject_name: "Order#total",
                   line: 30, range_begin: 10, description: "replace `>` with `>=`",
                   snippet: "x > 0", replacement: "x >= 0", carried: false)
    subject_ = ActiveMutator::Subject.new(
      name: subject_name, file: file,
      byte_range: 0...100, line_range: 25..40, constant_scope: "Order", kind: :instance
    )
    edit = ActiveMutator::Edit.new(
      range: range_begin...(range_begin + 5), replacement: replacement,
      description: description, operator: "ConditionalBoundary"
    )
    mutation = ActiveMutator::Mutation.new(
      subject: subject_, edit: edit, original_snippet: snippet, line: line,
      mutated_file_source: "", mutated_def_source: "", mutated_def_line: 25
    )
    ActiveMutator::Result.new(mutation: mutation, status: status, details: nil, carried: carried)
  end

  it "keeps formatting helpers private and ignores progress callbacks" do
    expect(reporter).not_to respond_to(:code_span)
    expect(reporter).not_to respond_to(:relative_path)
    reporter.on_result(build_result(:killed))
    expect(out.string).to eq("")
  end

  it "renders scores, counts, repo-relative paths, diffs, hidden ids, and accept hint" do
    survivor = build_result(:survived, line: 30)
    uncovered = build_result(:uncovered, file: "#{root}/app/models/user.rb", subject_name: "User#active?",
                                         line: 12, snippet: "true\n", replacement: "false",
                                         description: "replace `true` with `false`")
    killed = build_result(:killed, line: 28, carried: true)

    described_class.new(root: "#{root}/", out: out).summary([killed, survivor, uncovered], invalid_count: 2)
    text = out.string

    fps = ActiveMutator::Fingerprint.for_mutations(
      [killed.mutation, survivor.mutation, uncovered.mutation], root: root
    )
    s_id = fps.fetch(survivor.mutation).id
    u_id = fps.fetch(uncovered.mutation).id

    expect(text).to eq(<<~MD)
      ## Mutation Testing Summary

      **Mutation score:** 33.3% total · 50.0% covered

      killed: 1 · survived: 1 · timeout: 0 · error: 0 · uncovered: 1 · accepted: 0 · skipped: 0 · carried: 1 · invalid: 2

      ### `app/models/order.rb`

      <!-- active_mutator:#{s_id} -->
      - `app/models/order.rb:30` · `Order#total` · survived · `` replace `>` with `>=` ``

      ```diff
      - x > 0
      + x >= 0
      ```

      ### `app/models/user.rb`

      <!-- active_mutator:#{u_id} -->
      - `app/models/user.rb:12` · `User#active?` · uncovered · `` replace `true` with `false` ``

      ```diff
      - true
      - 
      + false
      ```

      To accept equivalent survivors, re-run with `--accept-survivors` (e.g. `bundle exec active_mutator --since origin/main --accept-survivors` or `--changed --accept-survivors`) and commit `.active_mutator_accepted.json`.
    MD
    expect(text).not_to include("/home/runner/work")
  end

  it "folds excess mutants per file into a details block and respects per_file" do
    survivors = Array.new(12) { |i| build_result(:survived, line: 10 + i, range_begin: i * 10) }
    reporter.summary(survivors, invalid_count: 0)
    text = out.string

    before_details, after_details = text.split("\n```\n\n<details>\n", 2)
    expect(before_details).not_to be_nil
    expect(before_details.scan("<!-- active_mutator:").size).to eq(7)
    (10..16).each { |line| expect(before_details).to include("`app/models/order.rb:#{line}`") }
    expect(after_details).to start_with("<summary>5 more</summary>\n\n<!-- active_mutator:")
    expect(after_details.scan("<!-- active_mutator:").size).to eq(5)
    (17..21).each { |line| expect(after_details).to include("`app/models/order.rb:#{line}`") }
    expect(after_details).to end_with("</details>\n\nTo accept equivalent survivors, " \
                                      "re-run with `--accept-survivors` " \
                                      "(e.g. `bundle exec active_mutator --since origin/main --accept-survivors` " \
                                      "or `--changed --accept-survivors`) and commit `.active_mutator_accepted.json`.\n")

    out.truncate(0)
    out.rewind
    described_class.new(root: root, per_file: 2, out: out).summary(survivors.first(3), invalid_count: 0)
    before2, after2 = out.string.split("\n<details>\n", 2)
    expect(before2.scan("<!-- active_mutator:").size).to eq(2)
    expect(after2).to include("<summary>1 more</summary>")
  end

  it "omits the accept hint, carried count, and file sections when there are no survivors or uncovered mutants" do
    reporter.summary([build_result(:killed)], invalid_count: 0)
    text = out.string
    expect(text).to include("**Mutation score:** 100.0% total · 100.0% covered")
    expect(text).not_to include("carried:", "--accept-survivors", "### ")
  end

  it "handles empty_plan and aborted runs cleanly" do
    reporter.summary([], invalid_count: 0, empty_plan: true)
    expect(out.string).to include("No mutants planned.")
    expect(out.string).not_to include("**Mutation score:**")

    out.truncate(0)
    out.rewind
    reporter.summary([build_result(:killed)], invalid_count: 0,
                                               aborted: { reason: :sigterm, in_flight: [], planned: 4 })
    expect(out.string).to include("Run aborted (SIGTERM) — Partial mutation score: 100.0% (1 of 4 mutants)")
  end

  it "uses injected fingerprints and works when root is nil" do
    survivor = build_result(:survived, file: "lib/a.rb")
    fp = ActiveMutator::Fingerprint.new(
      file: "lib/a.rb", subject: "Order#total", description: "d", original_snippet: "x", ordinal: 4
    )
    md = described_class.new(root: nil, out: out, fingerprints: { survivor.mutation => fp })
    md.summary([survivor], invalid_count: 0)
    expect(out.string).to include("### `lib/a.rb`")
    expect(out.string).to include("<!-- active_mutator:#{fp.id} -->")

    out.truncate(0)
    out.rewind
    setter_md = described_class.new(root: nil, out: out)
    setter_md.fingerprints = { survivor.mutation => fp }
    setter_md.summary([survivor], invalid_count: 0)
    expect(out.string).to include("<!-- active_mutator:#{fp.id} -->")
  end

  it "renders backticks, triple backticks, newlines, empty text, and @mentions inert inside code spans and fences" do
    tricky = build_result(
      :survived,
      description: "delete `` `@someone`\n\n@evil ``",
      snippet: "`inline`\n```\n@someone\n```",
      replacement: ""
    )
    empty_desc = build_result(:survived, description: "", range_begin: 40)
    leading_tick = build_result(:survived, description: "`@lead", range_begin: 60)
    trailing_tick = build_result(:survived, description: "@trail`", range_begin: 80)

    reporter.summary([tricky, empty_desc, leading_tick, trailing_tick], invalid_count: 0)
    text = out.string

    expect(text).to include("survived · ``` delete `` `@someone` @evil `` ```\n")
    expect(text).to include("\n````diff\n- `inline`\n- ```\n- @someone\n- ```\n+ \n````\n")
    expect(text).to include("survived · ` `\n")
    expect(text).to include("survived · `` `@lead ``\n")
    expect(text).to include("survived · `` @trail` ``\n")
  end
end
