require "tmpdir"

RSpec.describe ActiveMutator::VerdictStore do
  around do |example|
    Dir.mktmpdir do |dir|
      @root = dir
      @file = File.join(dir, "lib/counter.rb")
      example.run
    end
  end

  let(:config) { instance_double(ActiveMutator::Config, root: @root, operators: []) }
  let(:spec_digests) { { "spec/counter_spec.rb" => "spec digest" } }
  let(:map) { ActiveMutator::CoverageMap.new("records" => {}, "status_file" => "tmp/rspec_examples.txt") }

  def store(setup: "setup digest", specs: spec_digests, sources: { @file => "source digest" }, coverage: map)
    inputs = instance_double(ActiveMutator::RunInputs, setup: setup, source_digests: sources)
    allow(inputs).to receive(:spec_digests).with(coverage).and_return(specs)
    described_class.new(config, coverage, inputs: inputs)
  end

  def item(replacement = "0", kind: :instance, ids: ["./spec/counter_spec.rb[1:1]"], file: @file)
    subject = ActiveMutator::Subject.new(name: "Counter#count", file: file, byte_range: 0...12,
                                         line_range: 1..1, constant_scope: "Counter", kind: kind)
    edit = ActiveMutator::Edit.new(range: 10...11, replacement: replacement, description: "replace count")
    mutation = ActiveMutator::Mutation.new(subject: subject, edit: edit, original_snippet: "2", line: 1,
                                           mutated_file_source: "", mutated_def_source: "", mutated_def_line: 1)
    ActiveMutator::WorkItem.new(mutation: mutation, example_ids: ids,
                                timeout: 5, lane: :parallel)
  end

  def result(item, status)
    ActiveMutator::Result.new(mutation: item.mutation, status: status, details: nil)
  end

  def seed(item, setup: "setup digest", coverage: map, status: :killed, updated_at: nil)
    cache = store(setup: setup, coverage: coverage)
    @path = cache.path
    cache.partition([item])
    if updated_at
      allow(Time).to receive(:now).and_return(Time.at(updated_at))
      cache.save([result(item, status)], prune: false)
      RSpec::Mocks.space.proxy_for(Time).reset
    else
      cache.save([result(item, status)], prune: false)
    end
    cache
  end

  it "keeps cache parsing, merge, prune helpers, and signatures private" do
    cache = store
    expect(cache).not_to respond_to(:read_entries)
    expect(cache).not_to respond_to(:identity_and_signature)
    expect(described_class).not_to respond_to(:read_store!)
  end

  it "writes a store per context under .active_mutator/verdicts/ and keeps old context files" do
    work = item
    first = seed(work, setup: "before lock edit")
    second = seed(work, setup: "after lock edit")

    expect(first.path).not_to eq(second.path)
    expect(first.path).to eq(File.join(@root, ".active_mutator", "verdicts", "#{first.context}.json"))
    expect(File).to exist(first.path)
    expect(File).to exist(second.path)
    expect(store(setup: "before lock edit").partition([work]).last.map(&:status)).to eq([:killed])
  end

  it "rejects an entry claiming a missing signature" do
    work = item
    seed(work)
    data = JSON.parse(File.read(@path))
    data.fetch("entries").each_value { |entry| entry["signature"] = nil }
    File.write(@path, JSON.generate(data))

    expect(store(specs: {}).partition([work])).to eq([[work], []])
  end

  it "does not write verdicts for source files outside the planning snapshot" do
    work = item
    seed(work)
    cache = store(sources: {})
    cache.partition([work])
    cache.save([result(work, :killed)], prune: false)
    expect(JSON.parse(File.read(@path)).fetch("entries")).to be_empty
  end

  it "carries a method mutant when an unrelated spec changes and preserves updated_at" do
    work = item
    seed(work, updated_at: 1234.5)
    unrelated = ActiveMutator::CoverageMap.new("records" => { "./spec/other_spec.rb[1:1]" => [] },
                                             "status_file" => "tmp/rspec_examples.txt")
    changed = spec_digests.merge("spec/other_spec.rb" => "changed")
    carried_cache = store(specs: changed, coverage: unrelated)
    pending, carried = carried_cache.partition([work])
    expect(pending).to be_empty
    expect(carried.map(&:status)).to eq([:killed])

    allow(Time).to receive(:now).and_return(Time.at(9999.0))
    carried_cache.save(carried, prune: false)
    RSpec::Mocks.space.proxy_for(Time).reset

    saved_entry = JSON.parse(File.read(carried_cache.path)).fetch("entries").values.first
    expect(saved_entry.fetch("file")).to eq("lib/counter.rb")
    expect(saved_entry.fetch("updated_at")).to eq(1234.5)
  end

  it "writes version 3 verdicts with status_file and rejects an older schema" do
    work = item
    seed(work)
    data = JSON.parse(File.read(@path))
    expect(data.fetch("schema")).to eq(3)
    expect(data.fetch("status_file")).to eq("tmp/rspec_examples.txt")

    File.write(@path, JSON.generate(data.merge("schema" => 2)))
    expect(store.partition([work])).to eq([[work], []])
  end

  it "ignores results from a different setup" do
    work = item
    seed(work)

    expect(store(setup: "changed setup").partition([work])).to eq([[work], []])
  end

  it "reruns a mutant with a malformed entry or an unknown spec digest" do
    work = item
    seed(work)
    expect(store(specs: {}).partition([work])).to eq([[work], []])

    data = JSON.parse(File.read(@path))
    data.fetch("entries").each_value { |entry| entry["ignored"] = nil }
    File.write(@path, JSON.generate(data))
    expect(store.partition([work])).to eq([[work], []])
  end

  [
    ["status", "timeout"],
    ["killed_by", nil],
    ["killed_by", [42]],
    ["passed", []],
    ["passed", { "./spec/counter_spec.rb[1:1]" => 42 }],
    ["ignored", [42]],
    ["file", nil],
    ["file", 42],
    ["updated_at", nil],
    ["updated_at", "100"]
  ].each do |field, invalid|
    it "reruns a mutant when its stored #{field} is #{invalid.inspect}" do
      work = item
      seed(work)
      data = JSON.parse(File.read(@path))
      data.fetch("entries").each_value { |entry| entry[field] = invalid }
      File.write(@path, JSON.generate(data))

      expect(store.partition([work])).to eq([[work], []])
    end
  end

  it "ignores a cache with a malformed envelope" do
    work = item
    seed(work)
    data = JSON.parse(File.read(@path))
    [42, data.merge("entries" => nil), data.merge("context" => ""),
     data.merge("context" => "../escape"), data.merge("context" => "a/b"),
     data.merge("context" => "ctx\nbad"), data.merge("context" => 42),
     data.merge("status_file" => 42)].each do |invalid|
      File.write(@path, JSON.generate(invalid))
      expect(store.partition([work])).to eq([[work], []])
    end
  end

  it "only carries a verdict for the same source digest and covering set" do
    work = item
    seed(work)
    expect(store(sources: { @file => "changed" }).partition([work])).to eq([[work], []])
    expect(store(sources: {}).partition([work])).to eq([[work], []])
    different = item(ids: ["./spec/counter_spec.rb[1:2]"])
    expect(store.partition([different])).to eq([[different], []])
  end

  it "requires every covering spec digest and ignores the order of covering IDs" do
    ids = ["./spec/counter_spec.rb[1:1]", "./spec/other_spec.rb[1:1]"]
    work = item(ids: ids)
    specs = spec_digests.merge("spec/other_spec.rb" => "other digest")
    cache = store(specs: specs)
    cache.partition([work])
    cache.save([result(work, :killed)], prune: false)

    reversed = item(ids: ids.reverse)
    expect(store(specs: specs).partition([reversed]).last.map(&:status)).to eq([:killed])
    expect(store.partition([work])).to eq([[work], []])
    incomplete = store
    incomplete.partition([work])
    incomplete.save([result(work, :killed)], prune: false)
    expect(JSON.parse(File.read(incomplete.path)).fetch("entries")).to be_empty
    expect(store.partition([work])).to eq([[work], []])
  end

  it "invalidates only the method verdicts whose examples executed changed dependency files" do
    a, b = %w[./spec/counter_spec.rb[1:1] ./spec/counter_spec.rb[1:2]]
    left, right = item(ids: [a]), item("3", ids: [b])
    records = { a => [[File.join(@root, "lib/limits.rb"), 2], [@file, 2]], b => [[@file, 2]] }
    digests = { "lib/limits.rb" => "previous", "lib/counter.rb" => "source digest" }
    first = ActiveMutator::CoverageMap.new("records" => records, "digests" => digests, "status_file" => "tmp/rspec_examples.txt")
    cache = store(coverage: first)
    cache.partition([left, right])
    cache.save([result(left, :killed), result(right, :killed)], prune: false)

    reordered = ActiveMutator::CoverageMap.new("records" => records.transform_values(&:reverse),
                                               "digests" => digests, "status_file" => "tmp/rspec_examples.txt")
    expect(store(coverage: reordered).partition([left, right]).last.map(&:status)).to eq(%i[killed killed])

    changed = ActiveMutator::CoverageMap.new("records" => records,
                                             "digests" => digests.merge("lib/limits.rb" => "new"),
                                             "status_file" => "tmp/rspec_examples.txt")
    expect(store(coverage: changed).partition([left, right])).to eq([[left], [result(right, :killed).with(carried: true)]])
  end

  it "checks all candidate spec digests and example IDs for class-body verdicts" do
    work = item(kind: :class_body)
    other = "./spec/other_spec.rb[1:1]"
    another = "./spec/another_spec.rb[1:1]"
    records = { other => [], another => [] }
    specs = spec_digests.merge("spec/other_spec.rb" => "other digest", "spec/another_spec.rb" => "another digest")
    cached = store(specs: specs, coverage: ActiveMutator::CoverageMap.new("records" => records,
                                                                        "status_file" => "tmp/rspec_examples.txt"))
    cached.partition([work])
    cached.save([result(work, :survived)], prune: false)

    reordered = ActiveMutator::CoverageMap.new("records" => records.to_a.reverse.to_h,
                                               "status_file" => "tmp/rspec_examples.txt")
    expect(store(specs: specs.to_a.reverse.to_h, coverage: reordered).partition([work]).last.map(&:status))
      .to eq([:survived])
    expect(store(specs: specs, coverage: ActiveMutator::CoverageMap.new("records" => { another => [] },
                                                                        "status_file" => "tmp/rspec_examples.txt"))
            .partition([work])).to eq([[work], []])
    expect(store(specs: specs.merge("spec/other_spec.rb" => "changed"), coverage: reordered).partition([work]))
      .to eq([[work], []])
  end

  it "round-trips audit evidence and details with carried kills" do
    work = item
    cache = store
    cache.partition([work])
    fresh = result(work, :killed).with(details: "worker detail", killed_by: ["./spec/counter_spec.rb[1:1]"],
                                       passed: { "./spec/counter_spec.rb[1:2]" => "./spec/counter_spec.rb:5" },
                                       ignored: ["./spec/counter_spec.rb[1:3]"])
    cache.save([fresh], prune: false)

    expect(store.partition([work])).to eq([[], [fresh.with(carried: true)]])
  end

  it "prunes entries only when the plan is authoritative" do
    left, right = item("0"), item("3")
    seed(left)
    seed(right)
    cache = store
    cache.partition([left])
    cache.save([result(left, :killed), result(item("4"), :uncovered)], prune: true)

    expect(store.partition([left, right]).first).to eq([right])
    expect(JSON.parse(File.read(@path)).fetch("entries").size).to eq(1)
  end

  it "removes inconclusive verdicts instead of carrying them again" do
    timed_out, errored, inconclusive, skipped = %w[0 1 3 4].map { |value| item(value) }
    work = [timed_out, errored, inconclusive, skipped]
    work.each { |entry| seed(entry) }
    cache = store
    cache.partition(work)
    cache.discard(inconclusive.mutation)
    cache.save([result(timed_out, :timeout), result(errored, :error), result(inconclusive, :survived),
                result(skipped, :skipped)], prune: false)

    expect(JSON.parse(File.read(@path)).fetch("entries")).to be_empty
    expect(store.partition(work)).to eq([work, []])
  end

  it "merges results from overlapping scoped runs" do
    first, second = store, store
    left, right = item("0"), item("3")
    first.partition([left])
    second.partition([right])
    first.save([result(left, :killed)], prune: false)
    second.save([result(right, :survived)], prune: false)

    pending, carried = store.partition([left, right])
    expect(pending).to be_empty
    expect(carried.map(&:status)).to eq(%i[killed survived])
  end

  describe ".parse_duration" do
    it "parses positive durations in seconds, minutes, hours, days, and weeks" do
      expect(described_class.parse_duration("45s")).to eq(45.0)
      expect(described_class.parse_duration("30m")).to eq(1800.0)
      expect(described_class.parse_duration(" 1.5h ")).to eq(5400.0)
      expect(described_class.parse_duration("2D")).to eq(172_800.0)
      expect(described_class.parse_duration("1w")).to eq(604_800.0)
    end

    it "returns nil for invalid, zero, negative, or multiline durations" do
      [nil, "", "0d", "-1d", "10x", "1d\n2d", "abc"].each do |bad|
        expect(described_class.parse_duration(bad)).to be_nil, bad.inspect
      end
    end
  end

  describe ".merge" do
    def write_job_store(path, context: "ctx1", status_file: "tmp/examples.txt", entries: {})
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate(schema: 3, context: context, status_file: status_file, entries: entries))
    end

    def entry_hash(signature: "sig1", status: "killed", details: nil, file: "lib/counter.rb", updated_at: 100.0)
      {
        "signature" => signature, "status" => status, "details" => details,
        "killed_by" => ["./spec/counter_spec.rb[1:1]"], "passed" => {}, "ignored" => [],
        "file" => file, "updated_at" => updated_at
      }
    end

    it "merges two parallel jobs that each add 100 verdicts to a shared starting store" do
      start_entries = (0...20).to_h { |i| ["start-#{i}", entry_hash(signature: "s#{i}", updated_at: 50.0)] }
      job1_entries = start_entries.merge((0...100).to_h { |i| ["j1-#{i}", entry_hash(signature: "a#{i}", updated_at: 100.0)] })
      job2_entries = start_entries.merge((0...100).to_h { |i| ["j2-#{i}", entry_hash(signature: "b#{i}", updated_at: 110.0)] })

      job1 = File.join(@root, "job1/ctx1.json")
      job2 = File.join(@root, "job2/ctx1.json")
      out = File.join(@root, "merged.json")
      write_job_store(job1, entries: job1_entries)
      write_job_store(job2, entries: job2_entries)

      count = described_class.merge(out, [job1, job2])
      expect(count).to eq(220)
      payload = JSON.parse(File.read(out))
      expect(payload.fetch("schema")).to eq(3)
      expect(payload.fetch("context")).to eq("ctx1")
      expect(payload.fetch("status_file")).to eq("tmp/examples.txt")
      expect(payload.fetch("entries").size).to eq(220)
    end

    it "keeps the newest entry regardless of signature and resolves ties deterministically" do
      a = File.join(@root, "in/a.json")
      b = File.join(@root, "in/b.json")
      write_job_store(a, entries: {
        "same_sig" => entry_hash(signature: "sig-same", details: "first", updated_at: 10.0),
        "diff_older_first" => entry_hash(signature: "old-sig", status: "survived", updated_at: 50.0),
        "diff_newer_first" => entry_hash(signature: "new-sig", status: "killed", updated_at: 200.0),
        "diff_tie" => entry_hash(signature: "tie-a", status: "survived", updated_at: 150.0)
      })
      write_job_store(b, entries: {
        "same_sig" => entry_hash(signature: "sig-same", details: "second", updated_at: 999.0),
        "diff_older_first" => entry_hash(signature: "new-sig", status: "killed", updated_at: 80.0),
        "diff_newer_first" => entry_hash(signature: "old-sig", status: "survived", updated_at: 100.0),
        "diff_tie" => entry_hash(signature: "tie-b", status: "killed", updated_at: 150.0)
      })

      out = File.join(@root, "merged.json")
      expect(described_class.merge(out, [File.join(@root, "in")])).to eq(4)
      entries = JSON.parse(File.read(out)).fetch("entries")
      expect(entries.fetch("same_sig")).to include("details" => "second", "updated_at" => 999.0)
      expect(entries.fetch("diff_older_first")).to include("signature" => "new-sig", "status" => "killed")
      expect(entries.fetch("diff_newer_first")).to include("signature" => "new-sig", "status" => "killed")
      expect(entries.fetch("diff_tie")).to include("signature" => "tie-b", "status" => "killed")

      s1 = File.join(@root, "three/s1.json")
      s2 = File.join(@root, "three/s2.json")
      s3 = File.join(@root, "three/s3.json")
      write_job_store(s1, entries: { "k" => entry_hash(signature: "A", details: "a10", updated_at: 10.0) })
      write_job_store(s2, entries: { "k" => entry_hash(signature: "A", details: "a30", updated_at: 30.0) })
      write_job_store(s3, entries: { "k" => entry_hash(signature: "B", details: "b20", updated_at: 20.0) })

      [[s1, s2, s3], [s2, s1, s3]].each_with_index do |order, idx|
        target = File.join(@root, "three_out_#{idx}.json")
        expect(described_class.merge(target, order)).to eq(1)
        expect(JSON.parse(File.read(target)).fetch("entries").fetch("k"))
          .to include("signature" => "A", "details" => "a30", "updated_at" => 30.0)
      end
    end

    it "merges directory inputs by context into an output directory and preserves single-store status_file" do
      j1 = File.join(@root, "art1")
      j2 = File.join(@root, "art2")
      write_job_store(File.join(j1, "ctxA.json"), context: "ctxA", status_file: "sf_a", entries: { "k1" => entry_hash })
      write_job_store(File.join(j2, "ctxB.json"), context: "ctxB", status_file: "sf_b", entries: { "k2" => entry_hash })

      out_dir = File.join(@root, "verdicts_out")
      expect(described_class.merge(out_dir, [j1, j2])).to eq(2)
      expect(JSON.parse(File.read(File.join(out_dir, "ctxA.json"))).fetch("status_file")).to eq("sf_a")
      expect(JSON.parse(File.read(File.join(out_dir, "ctxB.json"))).fetch("status_file")).to eq("sf_b")
    end

    it "rejects missing arguments, missing paths, empty file merges, invalid stores, and mismatched contexts" do
      empty_dir = File.join(@root, "empty_dir")
      FileUtils.mkdir_p(empty_dir)
      empty_out_dir = File.join(@root, "empty_out_dir")
      expect(described_class.merge(empty_out_dir, [empty_dir])).to eq(0)
      expect(Dir).to exist(empty_out_dir)

      expect { described_class.merge(nil, []) }.to raise_error(ActiveMutator::Error, /usage: active_mutator verdicts merge/)
      expect { described_class.merge(nil, [File.join(@root, "a.json")]) }
        .to raise_error(ActiveMutator::Error, /usage: active_mutator verdicts merge/)
      expect { described_class.merge("out.json", []) }.to raise_error(ActiveMutator::Error, /usage: active_mutator verdicts merge/)
      expect { described_class.merge("out.json", [File.join(@root, "missing.json")]) }
        .to raise_error(ActiveMutator::Error, /verdict store not found/)

      single_in = File.join(@root, "single_in.json")
      single_out = File.join(@root, "single_out.json")
      write_job_store(single_in, context: "ctxS", status_file: "sf_s", entries: { "k1" => entry_hash })
      expect(described_class.merge(single_out, [single_in])).to eq(1)
      expect(JSON.parse(File.read(single_out))).to include("context" => "ctxS", "status_file" => "sf_s")

      expect { described_class.merge(File.join(@root, "out.json"), [empty_dir]) }
        .to raise_error(ActiveMutator::Error, /no verdict stores found/)

      bad_json = File.join(@root, "bad.json")
      File.write(bad_json, "{oops")
      expect { described_class.merge(File.join(@root, "out.json"), [bad_json]) }
        .to raise_error(ActiveMutator::Error, /unreadable verdict store/)

      [
        { schema: 2, context: "c", entries: {} },
        { schema: 3, context: "", entries: {} },
        { schema: 3, context: "../escape", entries: {} },
        { schema: 3, context: "a/b", entries: {} },
        { schema: 3, context: "ctx\nbad", entries: {} }
      ].each do |env|
        bad_env = File.join(@root, "bad_env.json")
        File.write(bad_env, JSON.generate(env))
        expect { described_class.merge(File.join(@root, "out.json"), [bad_env]) }
          .to raise_error(ActiveMutator::Error, /invalid verdict store/)
      end

      [
        { "status" => "killed" },
        entry_hash(signature: 42)
      ].each do |entry|
        bad_entry = File.join(@root, "bad_entry.json")
        write_job_store(bad_entry, entries: { "k" => entry })
        expect { described_class.merge(File.join(@root, "out.json"), [bad_entry]) }
          .to raise_error(ActiveMutator::Error, /invalid verdict entry k/)
      end

      ctx_a = File.join(@root, "a.json")
      ctx_b = File.join(@root, "b.json")
      write_job_store(ctx_a, context: "ctxA", entries: { "k1" => entry_hash })
      write_job_store(ctx_b, context: "ctxB", entries: { "k2" => entry_hash })
      expect { described_class.merge(File.join(@root, "out.json"), [ctx_a, ctx_b]) }
        .to raise_error(ActiveMutator::Error, /different contexts/)
    end
  end

  describe ".prune" do
    let(:real_inputs) do
      instance_double(ActiveMutator::RunInputs).tap do |inp|
        allow(inp).to receive(:setup) { |status_file: nil| "setup-#{status_file}" }
      end
    end

    def write_store_at(path, context:, status_file: "tmp/examples.txt", entries: {}, schema: 3)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate(schema: schema, context: context, status_file: status_file, entries: entries))
    end

    it "prunes deleted-file entries, aged entries, malformed entries, stale context files, locks, and legacy verdicts.json" do
      FileUtils.mkdir_p(File.dirname(@file))
      File.write(@file, "class Counter; end\n")

      op_file = File.join(@root, "custom_op.rb")
      File.write(op_file, "# loaded by prune\n")
      prune_cfg = ActiveMutator::CLI.parse(["--operator", "custom_op.rb"]).with(root: @root)
      allow(ActiveMutator::Runner).to receive(:load_operators).and_call_original

      ctx = described_class.context_for(inputs: real_inputs, status_file: "tmp/examples.txt")
      verdicts_dir = File.join(@root, ".active_mutator", "verdicts")
      current_path = File.join(verdicts_dir, "#{ctx}.json")

      entry_template = lambda do |file, updated_at|
        {
          "signature" => "sig", "status" => "killed", "details" => nil,
          "killed_by" => [], "passed" => {}, "ignored" => [],
          "file" => file, "updated_at" => updated_at
        }
      end

      write_store_at(current_path, context: ctx, entries: {
        "keep_exact" => entry_template.call("lib/counter.rb", 900.0),
        "deleted_file" => entry_template.call("lib/gone.rb", 950.0),
        "too_old" => entry_template.call("lib/counter.rb", 899.9),
        "malformed" => { "status" => "killed" }
      })

      stale_ctx_path = File.join(verdicts_dir, "old_context.json")
      write_store_at(stale_ctx_path, context: "old_context", entries: { "s1" => entry_template.call("lib/counter.rb", 950.0),
                                                                        "s2" => entry_template.call("lib/counter.rb", 950.0) })
      File.write("#{stale_ctx_path}.lock", "")

      # Mismatched internal context under a filename matching `expected` for status_file="sf_other"
      other_ctx = described_class.context_for(inputs: real_inputs, status_file: "sf_other")
      mismatched_path = File.join(verdicts_dir, "#{other_ctx}.json")
      write_store_at(mismatched_path, context: "stale_inner_context", status_file: "sf_other",
                     entries: { "mm" => entry_template.call("lib/counter.rb", 950.0) })

      misnamed_path = File.join(verdicts_dir, "wrong_name.json")
      write_store_at(misnamed_path, context: ctx, entries: { "m1" => entry_template.call("lib/counter.rb", 950.0) })

      corrupt_path = File.join(verdicts_dir, "corrupt.json")
      File.write(corrupt_path, "{not-json")

      non_hash_entries = File.join(verdicts_dir, "bad_shape.json")
      File.write(non_hash_entries, JSON.generate(schema: 3, context: ctx, entries: nil))

      legacy_path = File.join(@root, ".active_mutator", "verdicts.json")
      write_store_at(legacy_path, context: ctx, entries: { "leg1" => entry_template.call("lib/counter.rb", 950.0),
                                                            "leg2" => entry_template.call("lib/counter.rb", 950.0) })

      stats = described_class.prune(prune_cfg, older_than: 100.0, inputs: real_inputs, now: 1000.0)
      expect(ActiveMutator::Runner).to have_received(:load_operators).with(prune_cfg)
      expect(stats).to eq(entries_removed: 9, contexts_removed: 6, entries_kept: 1)

      kept_entries = JSON.parse(File.read(current_path)).fetch("entries")
      expect(kept_entries.keys).to eq(["keep_exact"])

      [stale_ctx_path, "#{stale_ctx_path}.lock", mismatched_path, misnamed_path,
       corrupt_path, non_hash_entries, legacy_path].each do |removed|
        expect(File).not_to exist(removed)
      end

      # Re-pruning clean state without older_than keeps ancient untouched entries without rewriting the store
      allow(ActiveMutator::AtomicFile).to receive(:write).and_call_original
      expect(described_class.prune(prune_cfg, older_than: nil, inputs: real_inputs, now: 1_000_000.0))
        .to eq(entries_removed: 0, contexts_removed: 0, entries_kept: 1)
      expect(ActiveMutator::AtomicFile).not_to have_received(:write)

      # Calling prune with default inputs constructs real RunInputs
      default_ctx = described_class.context_for(inputs: ActiveMutator::RunInputs.new(prune_cfg), status_file: nil)
      default_path = File.join(verdicts_dir, "#{default_ctx}.json")
      write_store_at(default_path, context: default_ctx, status_file: nil,
                     entries: { "keep_default" => entry_template.call("lib/counter.rb", 500.0) })
      expect(Dir.chdir(@root) { described_class.prune(prune_cfg) })
        .to eq(entries_removed: 1, contexts_removed: 1, entries_kept: 1)
      expect(File).to exist(default_path)
      expect(File).not_to exist(current_path)
    end
  end

  describe "#last_seen across prior context stores" do
    def write_sibling(path, context:, entries:, schema: 3)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate(schema: schema, context: context, status_file: "tmp/examples.txt", entries: entries))
    end

    it "records the newest valid updated_at from sibling contexts, ignores @path and invalid data, and omits unseen keys" do
      current = store
      verdicts_dir = File.dirname(current.path)
      unseen_item = item("0")
      seen_item = item("1")
      current.partition([unseen_item, seen_item])

      seen_key = current.instance_variable_get(:@keys).fetch(seen_item.mutation).first
      entry = lambda do |ts|
        { signature: "old-sig", status: "killed", details: nil, killed_by: ["spec"],
          passed: {}, ignored: [], file: "lib/counter.rb", updated_at: ts }
      end

      # Put a higher timestamp in @path (current context) — must be ignored
      write_sibling(current.path, context: current.context, entries: { seen_key => entry.call(999.0) })
      # Corrupt and invalid-envelope siblings — must be skipped
      File.write(File.join(verdicts_dir, "corrupt.json"), "{bad")
      write_sibling(File.join(verdicts_dir, "bad_env.json"), context: "bad_env", entries: {}, schema: 99)
      # Sibling with invalid entry — must be skipped
      write_sibling(File.join(verdicts_dir, "bad_entry.json"), context: "bad_entry",
                    entries: { seen_key => { "updated_at" => 888.0 } })

      write_sibling(File.join(verdicts_dir, "ctx_a.json"), context: "ctx_a", entries: { seen_key => entry.call(100.0) })
      write_sibling(File.join(verdicts_dir, "ctx_b.json"), context: "ctx_b", entries: { seen_key => entry.call(300.0) })

      reloaded = store
      expect(reloaded).not_to respond_to(:record_prior_seen)
      expect(reloaded).not_to respond_to(:prior_updated_at)
      reloaded.partition([unseen_item, seen_item])
      expect(reloaded.last_seen).to eq(seen_item.mutation => 300.0)
      expect(reloaded.last_seen).not_to have_key(unseen_item.mutation)

      # Reverse order picks the same max timestamp
      write_sibling(File.join(verdicts_dir, "ctx_a.json"), context: "ctx_a", entries: { seen_key => entry.call(300.0) })
      write_sibling(File.join(verdicts_dir, "ctx_b.json"), context: "ctx_b", entries: { seen_key => entry.call(100.0) })
      reversed = store
      reversed.partition([unseen_item, seen_item])
      expect(reversed.last_seen).to eq(seen_item.mutation => 300.0)
    end
  end
end
