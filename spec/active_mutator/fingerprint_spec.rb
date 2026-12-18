RSpec.describe ActiveMutator::Fingerprint do
  def mutation(desc, snippet, range_begin, subject_name: "Calc#go", file: "/root/lib/calc.rb")
    subject_ = ActiveMutator::Subject.new(name: subject_name, file: file, byte_range: 0...100,
                                        line_range: 1..10, constant_scope: "Calc", kind: :instance)
    ActiveMutator::Mutation.new(
      subject: subject_,
      edit: ActiveMutator::Edit.new(range: range_begin...(range_begin + 1), replacement: "x", description: desc),
      original_snippet: snippet, line: 2,
      mutated_file_source: "", mutated_def_source: "", mutated_def_line: 1
    )
  end

  it "assigns ordinals to identical mutants in source order" do
    m1 = mutation("replace `>` with `>=`", ">", 10)
    m2 = mutation("replace `>` with `>=`", ">", 30)
    m3 = mutation("force condition to `true`", "a > 0", 5)
    fps = described_class.for_mutations([m2, m3, m1], root: "/root")
    expect(fps[m1].ordinal).to eq(0)   # earlier byte offset
    expect(fps[m2].ordinal).to eq(1)
    expect(fps[m3].ordinal).to eq(0)
    expect(fps[m1]).not_to eq(fps[m2]) # collision resolved
    expect(fps[m1].file).to eq("lib/calc.rb") # relative, portable
  end

  it "produces a stable 16-char hex id insensitive to line shifts and handles trailing slashes or nil root" do
    m1 = mutation("replace `>` with `>=`", ">", 10, file: "/root/app/models/order.rb")
    m1_moved = ActiveMutator::Mutation.new(
      subject: m1.subject.with(line_range: 11..20),
      edit: m1.edit, original_snippet: m1.original_snippet, line: 12,
      mutated_file_source: "", mutated_def_source: "", mutated_def_line: 11
    )
    fp1 = described_class.for_mutations([m1], root: "/root/").fetch(m1)
    fp2 = described_class.for_mutations([m1_moved], root: "/root").fetch(m1_moved)
    expected = Digest::SHA256.hexdigest(JSON.generate([
                                                       "app/models/order.rb", "Calc#go", "replace `>` with `>=`", ">", 0
                                                     ]))[0, 16]

    expect(fp1.id).to eq(expected)
    expect(fp1.id.length).to eq(16)
    expect(fp1.id).to eq(fp2.id)

    abs_fp = described_class.for_mutations([m1], root: nil).fetch(m1)
    expect(abs_fp.file).to eq("/root/app/models/order.rb")
  end

  it "scopes ordinal counters per file so same-named subjects in different files stay independent" do
    first = mutation("replace `>` with `>=`", ">", 10, subject_name: "Object#run", file: "/root/lib/a.rb")
    second = mutation("replace `>` with `>=`", ">", 30, subject_name: "Object#run", file: "/root/lib/b.rb")

    together = described_class.for_mutations([first, second], root: "/root")
    expect(together[first].ordinal).to eq(0)
    expect(together[second].ordinal).to eq(0)
    expect(together[second].id).to eq(described_class.for_mutations([second], root: "/root")[second].id)
  end
end
