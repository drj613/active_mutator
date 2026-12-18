RSpec.describe ActiveMutator::MutantCap do
  def build_mutation(file:, line:, operator: "Literal", description: "d", snippet: "1", replacement: "2",
                     range_begin: 0, subject_name: "Foo#bar")
    subject = ActiveMutator::Subject.new(
      name: subject_name, file: file, byte_range: 0...200, line_range: 1..50,
      constant_scope: "Foo", kind: :instance
    )
    edit = ActiveMutator::Edit.new(
      range: range_begin...(range_begin + 1), replacement: replacement,
      description: description, operator: operator
    )
    ActiveMutator::Mutation.new(
      subject: subject, edit: edit, original_snippet: snippet, line: line,
      mutated_file_source: "", mutated_def_source: "", mutated_def_line: 1
    )
  end

  it "keeps cap helpers private" do
    instance = described_class.new(fingerprints: {}, max_per_line: nil, max_per_file: nil,
                                   max_mutants: nil, seed: 0)
    expect(instance).not_to respond_to(:cap_by_line)
    expect(instance).not_to respond_to(:pick)
  end

  it "spreads --max-mutants round-robin across files rather than starving later files" do
    mutations = %w[lib/a.rb lib/b.rb lib/c.rb].flat_map do |path|
      50.times.map { |i| build_mutation(file: "/repo/#{path}", line: i + 1, range_begin: i * 10) }
    end
    fps = ActiveMutator::Fingerprint.for_mutations(mutations, root: "/repo")

    result = described_class.apply(mutations, fingerprints: fps, max_mutants: 30, seed: 0)

    expect(result.dropped_total).to eq(120)
    expect(result.mutations.size).to eq(30)
    by_file = result.mutations.group_by { |m| fps.fetch(m).file }.transform_values(&:size)
    expect(by_file).to eq("lib/a.rb" => 10, "lib/b.rb" => 10, "lib/c.rb" => 10)
    expect(result.dropped_by_file).to eq(
      "lib/a.rb" => { "max_per_line" => 0, "max_per_file" => 0, "max_mutants" => 40 },
      "lib/b.rb" => { "max_per_line" => 0, "max_per_file" => 0, "max_mutants" => 40 },
      "lib/c.rb" => { "max_per_line" => 0, "max_per_file" => 0, "max_mutants" => 40 }
    )
    # Restores canonical source order across files
    expect(result.mutations.map { |m| mutations.index(m) }).to eq(result.mutations.map { |m| mutations.index(m) }.sort)
  end

  it "caps per line deterministically with --seed and lets different seeds pick other operators" do
    source = "class Check\n  def ok(a, b)\n    a && b > 0\n  end\nend\n"
    subject = ActiveMutator::Subject.new(
      name: "Check#ok", file: "/repo/lib/check.rb", byte_range: 14...source.bytesize - 4,
      line_range: 2..4, constant_scope: "Check", kind: :instance
    )
    mutations = ActiveMutator::Engine.new.analyze(subject, source: source).mutations
    line3 = mutations.select { |m| m.line == 3 }
    expect(line3.size).to be > 3
    fps = ActiveMutator::Fingerprint.for_mutations(mutations, root: "/repo")

    first = described_class.apply(mutations, fingerprints: fps, max_per_line: 1, seed: 42)
    second = described_class.apply(mutations, fingerprints: fps, max_per_line: 1, seed: 42)
    top_two = described_class.apply(mutations, fingerprints: fps, max_per_line: 2, seed: 42)

    expect(first.mutations.size).to eq(1)
    expect(first.mutations).to eq(second.mutations)
    expect(top_two.mutations).to include(first.mutations.first)
    # Verify pick selects lowest-ranked hash, not highest (kills .first -> .last)
    expected_line_pick = line3.min_by do |m|
      fp = fps.fetch(m)
      Digest::SHA256.digest(JSON.generate([42, fp.file, fp.subject, m.line, m.edit.operator,
                                           fp.description, fp.original_snippet, m.edit.replacement, fp.ordinal]))
    end
    expect(first.mutations).to eq([expected_line_pick])
    expect(first.dropped_by_file).to eq(
      "lib/check.rb" => { "max_per_line" => line3.size - 1, "max_per_file" => 0, "max_mutants" => 0 }
    )

    picked_operators = (0..30).map do |s|
      described_class.apply(mutations, fingerprints: fps, max_per_line: 1, seed: s).mutations.first.edit.operator
    end.uniq
    expect(picked_operators.size).to be > 1
  end

  it "keeps round-robin fairness when file sizes differ and varies file ring order with --seed" do
    uneven = 3.times.map { |i| build_mutation(file: "/repo/lib/a.rb", line: i + 1, range_begin: i * 10) } +
             [build_mutation(file: "/repo/lib/b.rb", line: 1, range_begin: 0)]
    fps_uneven = ActiveMutator::Fingerprint.for_mutations(uneven, root: "/repo")
    fair = described_class.apply(uneven, fingerprints: fps_uneven, max_mutants: 2, seed: 0)
    expect(fair.mutations.map { |m| fps_uneven.fetch(m).file }).to eq(["lib/a.rb", "lib/b.rb"])

    mutations = %w[lib/a.rb lib/b.rb lib/c.rb].map do |path|
      build_mutation(file: "/repo/#{path}", line: 1)
    end
    fps = ActiveMutator::Fingerprint.for_mutations(mutations, root: "/repo")

    picked_files = (0..20).map do |s|
      res = described_class.apply(mutations, fingerprints: fps, max_mutants: 1, seed: s)
      fps.fetch(res.mutations.first).file
    end.uniq
    expect(picked_files).to contain_exactly("lib/a.rb", "lib/b.rb", "lib/c.rb")
  end

  it "reports nothing capped when a file is below max_per_file and preserves source order across caps" do
    under = 4.times.map { |i| build_mutation(file: "/repo/lib/small.rb", line: i + 1, range_begin: i * 10) }
    fps_under = ActiveMutator::Fingerprint.for_mutations(under, root: "/repo")
    res_under = described_class.apply(under, fingerprints: fps_under, max_per_file: 7)

    expect(res_under.mutations).to eq(under)
    expect(res_under.dropped_total).to eq(0)
    expect(res_under.dropped_by_file).to eq({})

    over = 10.times.map { |i| build_mutation(file: "/repo/lib/big.rb", line: 1 + (i / 2), range_begin: i * 10) }
    fps_all = ActiveMutator::Fingerprint.for_mutations(under + over, root: "/repo")
    res_combined = described_class.apply(under + over, fingerprints: fps_all, max_per_line: 1, max_per_file: 4)

    expect(res_combined.dropped_total).to eq(6)
    expect(res_combined.dropped_by_file).to eq(
      "lib/big.rb" => { "max_per_line" => 5, "max_per_file" => 1, "max_mutants" => 0 }
    )
    expect(res_combined.mutations.count { |m| m.subject.file.end_with?("small.rb") }).to eq(4)
    expect(res_combined.mutations.count { |m| m.subject.file.end_with?("big.rb") }).to eq(4)
    indices = res_combined.mutations.map { |m| (under + over).index(m) }
    expect(indices).to eq(indices.sort)
  end

  it "prefers unseen mutants and then oldest last_seen timestamps across per-line, per-file, and total caps" do
    line_unseen = build_mutation(file: "/repo/lib/a.rb", line: 1, range_begin: 10)
    line_old = build_mutation(file: "/repo/lib/a.rb", line: 1, range_begin: 20)
    line_new = build_mutation(file: "/repo/lib/a.rb", line: 1, range_begin: 30)
    file_b_unseen = build_mutation(file: "/repo/lib/b.rb", line: 1, range_begin: 40)
    file_b_old = build_mutation(file: "/repo/lib/b.rb", line: 2, range_begin: 50)
    file_b_new = build_mutation(file: "/repo/lib/b.rb", line: 3, range_begin: 60)
    all = [line_new, line_old, line_unseen, file_b_new, file_b_old, file_b_unseen]
    fps = ActiveMutator::Fingerprint.for_mutations(all, root: "/repo")
    last_seen = { line_old => 10.0, line_new => 20.0, file_b_old => 10.0, file_b_new => 20.0 }

    per_line = described_class.apply(all.first(3), fingerprints: fps, max_per_line: 2, seed: 0, last_seen: last_seen)
    expect(per_line.mutations).to contain_exactly(line_unseen, line_old)

    per_file = described_class.apply(all.last(3), fingerprints: fps, max_per_file: 2, seed: 0, last_seen: last_seen)
    expect(per_file.mutations).to contain_exactly(file_b_unseen, file_b_old)

    total_two = described_class.apply(all, fingerprints: fps, max_mutants: 2, seed: 0, last_seen: last_seen)
    expect(total_two.mutations).to contain_exactly(line_unseen, file_b_unseen)

    total_three = described_class.apply(all, fingerprints: fps, max_mutants: 3, seed: 0, last_seen: last_seen)
    expect(total_three.mutations).to include(line_unseen, file_b_unseen)
    expect(total_three.mutations).not_to include(line_new, file_b_new)

    total_four = described_class.apply(all, fingerprints: fps, max_mutants: 4, seed: 0, last_seen: last_seen)
    expect(total_four.mutations).to contain_exactly(line_unseen, file_b_unseen, line_old, file_b_old)
  end
end
