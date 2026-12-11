require "fileutils"
require "tmpdir"

RSpec.describe ActiveMutator::BaselineDelta do
  let(:root) { "/project" }

  def coverage_map(records)
    ActiveMutator::CoverageMap.new("version" => 2, "records" => records, "times" => {}, "digests" => {})
  end

  let(:records) do
    {
      "./spec/a_spec.rb[1:1]" => [["/project/lib/a.rb", 3]],
      "./spec/b_spec.rb[1:1]" => [["/project/lib/b.rb", 9]]
    }
  end

  def compute(old_d, new_d, recs: records)
    described_class.compute(old_digests: old_d, new_digests: new_d,
                            coverage_map: coverage_map(recs), root: root)
  end

  it "is empty when nothing changed" do
    d = { "lib/a.rb" => "x" }
    delta = compute(d, d)
    expect(delta.full?).to be(false)
    expect(delta.rerun_spec_files).to eq([])
    expect(delta.rerun_example_ids).to eq([])
  end

  it "re-runs a changed spec file" do
    delta = compute({ "spec/a_spec.rb" => "x" }, { "spec/a_spec.rb" => "y" })
    expect(delta.full?).to be(false)
    expect(delta.rerun_spec_files).to eq(["spec/a_spec.rb"])
  end

  it "re-runs a NEW spec file" do
    delta = compute({}, { "spec/new_spec.rb" => "y" })
    expect(delta.rerun_spec_files).to eq(["spec/new_spec.rb"])
  end

  it "re-runs examples covering a changed source file" do
    delta = compute({ "lib/a.rb" => "x" }, { "lib/a.rb" => "y" })
    expect(delta.rerun_example_ids).to eq(["./spec/a_spec.rb[1:1]"])
  end

  it "sorts re-run spec files regardless of digest order" do
    delta = compute({ "spec/b_spec.rb" => "x", "spec/a_spec.rb" => "x" },
                    { "spec/b_spec.rb" => "y", "spec/a_spec.rb" => "y" })
    expect(delta.rerun_spec_files).to eq(["spec/a_spec.rb", "spec/b_spec.rb"])
  end

  it "does not also list example ids from a spec file that is re-run whole" do
    # RSpec treats `spec/a_spec.rb spec/a_spec.rb[1:1]` as "only 1:1 from
    # a_spec.rb", which would silently skip examples added in the same edit.
    delta = compute({ "lib/a.rb" => "x", "spec/a_spec.rb" => "x" },
                    { "lib/a.rb" => "y", "spec/a_spec.rb" => "y" })
    expect(delta.rerun_spec_files).to eq(["spec/a_spec.rb"])
    expect(delta.rerun_example_ids).to eq([])
  end

  it "drops records for a deleted spec file that owned records" do
    delta = compute({ "spec/a_spec.rb" => "x" }, {})
    expect(delta.full?).to be(false)
    expect(delta.drop_example_ids).to eq(["./spec/a_spec.rb[1:1]"])
  end

  it "does not re-run examples from a deleted spec file that covered a changed source file" do
    recs = {
      "./spec/gone_spec.rb[1:1]" => [["/project/lib/a.rb", 1]],
      "./spec/keep_spec.rb[1:1]" => [["/project/lib/a.rb", 2]]
    }
    delta = compute(
      { "lib/a.rb" => "1", "spec/gone_spec.rb" => "x", "spec/keep_spec.rb" => "k" },
      { "lib/a.rb" => "2", "spec/keep_spec.rb" => "k" },
      recs: recs
    )
    expect(delta.full?).to be(false)
    expect(delta.rerun_example_ids).to eq(["./spec/keep_spec.rb[1:1]"])
    expect(delta.drop_example_ids).to eq(["./spec/gone_spec.rb[1:1]"])
  end

  it "does not re-run examples from a deleted spec file that covered a deleted source file" do
    recs = {
      "./spec/gone_spec.rb[1:1]" => [["/project/lib/a.rb", 1]],
      "./spec/keep_spec.rb[1:1]" => [["/project/lib/a.rb", 2]]
    }
    delta = compute(
      { "lib/a.rb" => "1", "spec/gone_spec.rb" => "x", "spec/keep_spec.rb" => "k" },
      { "spec/keep_spec.rb" => "k" },
      recs: recs
    )
    expect(delta.rerun_example_ids).to eq(["./spec/keep_spec.rb[1:1]"])
    expect(delta.drop_example_ids).to eq(["./spec/gone_spec.rb[1:1]"])
    expect(delta.drop_source_files).to eq(["/project/lib/a.rb"])
  end

  it "deduplicates rerun_example_ids when multiple changed source files share a covering example" do
    recs = {
      "./spec/a_spec.rb[1:1]" => [["/project/lib/a.rb", 1], ["/project/lib/b.rb", 1]]
    }
    delta = compute(
      { "lib/a.rb" => "1", "lib/b.rb" => "1" },
      { "lib/a.rb" => "2", "lib/b.rb" => "2" },
      recs: recs
    )
    expect(delta.rerun_example_ids).to eq(["./spec/a_spec.rb[1:1]"])
  end

  it "drops stale rerun example ids whose spec file is missing on disk" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "spec"))
      File.write(File.join(dir, "spec/keep_spec.rb"), "RSpec.describe(Object) {}\n")
      recs = {
        "./spec/ghost_spec.rb[1:1]" => [[File.join(dir, "lib/a.rb"), 1]],
        "./spec/keep_spec.rb[1:1]" => [[File.join(dir, "lib/a.rb"), 2]]
      }
      delta = described_class.compute(
        old_digests: { "lib/a.rb" => "1", "spec/keep_spec.rb" => "k" },
        new_digests: { "lib/a.rb" => "2", "spec/keep_spec.rb" => "k" },
        coverage_map: coverage_map(recs),
        root: dir
      )
      expect(delta.full?).to be(false)
      expect(delta.rerun_example_ids).to eq(["./spec/keep_spec.rb[1:1]"])
      expect(delta.drop_example_ids).to eq(["./spec/ghost_spec.rb[1:1]"])
    end
  end

  it "keeps rerun example ids listed in new_digests without requiring them on disk" do
    Dir.mktmpdir do |dir|
      recs = {
        "./spec/gone_spec.rb[1:1]" => [[File.join(dir, "lib/a.rb"), 1]],
        "./spec/keep_spec.rb[1:1]" => [[File.join(dir, "lib/a.rb"), 2]]
      }
      delta = described_class.compute(
        old_digests: { "lib/a.rb" => "1", "spec/gone_spec.rb" => "x", "spec/keep_spec.rb" => "k" },
        new_digests: { "lib/a.rb" => "2", "spec/keep_spec.rb" => "k" },
        coverage_map: coverage_map(recs),
        root: dir
      )
      expect(delta.rerun_example_ids).to eq(["./spec/keep_spec.rb[1:1]"])
      expect(delta.drop_example_ids).to eq(["./spec/gone_spec.rb[1:1]"])
    end
  end

  it "drops a deleted source file from records" do
    delta = compute({ "lib/a.rb" => "x" }, {})
    expect(delta.drop_source_files).to eq(["/project/lib/a.rb"])
  end

  it "does not drop a source file that changed but still exists" do
    delta = compute({ "lib/a.rb" => "x" }, { "lib/a.rb" => "y" })
    expect(delta.drop_source_files).to eq([])
  end

  it "does not re-run examples for an added source file" do
    delta = compute({}, { "lib/a.rb" => "y" })
    expect(delta.rerun_example_ids).to eq([])
  end

  it "treats spec/support paths themselves as full triggers" do
    expect(described_class.full_trigger?("spec/support/helpers.rb")).to be(true)
    expect(described_class.full_trigger?("spec/a_spec.rb")).to be(false)
  end

  it "goes full for any spec/support change" do
    expect(compute({ "spec/support/helpers.rb" => "x" }, { "spec/support/helpers.rb" => "y" }).full?).to be(true)
    expect(compute({ "spec/support/helpers.rb" => "x" }, {}).full?).to be(true)
  end

  it "goes full for a pre-existing changed spec file that owns no records (support-like)" do
    delta = compute({ "spec/shared_stuff.rb" => "x" }, { "spec/shared_stuff.rb" => "y" })
    expect(delta.full?).to be(true)
  end

  it "goes full for a deleted spec file that owned no records" do
    expect(compute({ "spec/shared_stuff.rb" => "x" }, {}).full?).to be(true)
  end

  it "sorts rerun_example_ids rather than preserving discovery order" do
    recs = {
      "./spec/b_spec.rb[1:1]" => [["/project/lib/z.rb", 1]],
      "./spec/a_spec.rb[1:1]" => [["/project/lib/z.rb", 2]],
      "./spec/c_spec.rb[1:1]" => [["/project/lib/z.rb", 3]]
    }
    delta = compute({ "lib/z.rb" => "x" }, { "lib/z.rb" => "y" }, recs: recs)
    expect(delta.rerun_example_ids)
      .to eq(["./spec/a_spec.rb[1:1]", "./spec/b_spec.rb[1:1]", "./spec/c_spec.rb[1:1]"])
  end

  it "sorts drop_example_ids rather than preserving discovery order" do
    recs = {
      "./spec/a_spec.rb[2:1]" => [["/project/lib/z.rb", 1]],
      "./spec/a_spec.rb[3:1]" => [["/project/lib/z.rb", 1]],
      "./spec/a_spec.rb[1:1]" => [["/project/lib/z.rb", 2]]
    }
    delta = compute({ "spec/a_spec.rb" => "x" }, {}, recs: recs)
    expect(delta.drop_example_ids)
      .to eq(["./spec/a_spec.rb[1:1]", "./spec/a_spec.rb[2:1]", "./spec/a_spec.rb[3:1]"])
  end

  it "sorts drop_source_files rather than preserving discovery order" do
    d = { "lib/z.rb" => "x", "lib/a.rb" => "y", "lib/m.rb" => "w" }
    delta = compute(d, {}, recs: {})
    expect(delta.drop_source_files).to eq(["/project/lib/a.rb", "/project/lib/m.rb", "/project/lib/z.rb"])
  end

  it "goes full when non-rb keys change (Gemfile.lock, .rspec)" do
    expect(compute({ "Gemfile.lock" => "x" }, { "Gemfile.lock" => "y" }).full?).to be(true)
    expect(compute({ ".rspec" => "x" }, { ".rspec" => "y" }).full?).to be(true)
  end

  describe "newly-covering candidates (#11)" do
    def project(files)
      Dir.mktmpdir do |dir|
        files.each do |rel, content|
          abs = File.join(dir, rel)
          FileUtils.mkdir_p(File.dirname(abs))
          File.write(abs, content)
        end
        yield dir
      end
    end

    it "re-runs an unchanged spec file that references the changed constant but covers none of it" do
      project(
        "lib/invoice.rb" => "class Invoice; def total; 1; end; end\n",
        "spec/invoice_shared_spec.rb" => "RSpec.describe Invoice do; end\n",
        "spec/other_spec.rb" => "RSpec.describe Object do; end\n"
      ) do |root|
        recs = { "./spec/other_spec.rb[1:1]" => [[File.join(root, "lib/other.rb"), 1]] }
        delta = described_class.compute(
          old_digests: { "lib/invoice.rb" => "x" }, new_digests: { "lib/invoice.rb" => "y" },
          coverage_map: coverage_map(recs), root: root
        )
        expect(delta.full?).to be(false)
        expect(delta.rerun_spec_files).to eq(["spec/invoice_shared_spec.rb"])
      end
    end

    it "does not re-run a referencing spec file that already covers the changed file" do
      project(
        "lib/invoice.rb" => "class Invoice; def total; 1; end; end\n",
        "spec/invoice_spec.rb" => "RSpec.describe Invoice do; end\n"
      ) do |root|
        recs = { "./spec/invoice_spec.rb[1:1]" => [[File.join(root, "lib/invoice.rb"), 1]] }
        delta = described_class.compute(
          old_digests: { "lib/invoice.rb" => "x" }, new_digests: { "lib/invoice.rb" => "y" },
          coverage_map: coverage_map(recs), root: root
        )
        expect(delta.rerun_spec_files).to eq([])
        expect(delta.rerun_example_ids).to eq(["./spec/invoice_spec.rb[1:1]"])
      end
    end

    it "scans newly added source files too" do
      project(
        "lib/invoice.rb" => "class Invoice; end\n",
        "spec/invoice_shared_spec.rb" => "RSpec.describe Invoice do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: {}, new_digests: { "lib/invoice.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.rerun_spec_files).to eq(["spec/invoice_shared_spec.rb"])
      end
    end

    it "reads the spec-file set only once across multiple changed source files" do
      project(
        "lib/invoice.rb" => "class Invoice; end\n",
        "lib/order.rb" => "class Order; end\n",
        "spec/invoice_shared_spec.rb" => "RSpec.describe Invoice do; end\n"
      ) do |root|
        # The memoized spec-contents cache must survive the whole compute call
        # (a per-iteration rebuild is the O(changed x specs) IO regression).
        expect(Dir).to receive(:[]).once.and_call_original
        described_class.compute(
          old_digests: { "lib/invoice.rb" => "x", "lib/order.rb" => "x" },
          new_digests: { "lib/invoice.rb" => "y", "lib/order.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
      end
    end

    it "falls back to a full run when the referencing set exceeds half of all spec files" do
      project(
        "lib/invoice.rb" => "class Invoice; end\n",
        "spec/a_spec.rb" => "RSpec.describe Invoice do; end\n",
        "spec/b_spec.rb" => "RSpec.describe Invoice do; end\n",
        "spec/c_spec.rb" => "RSpec.describe Object do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: { "lib/invoice.rb" => "x" }, new_digests: { "lib/invoice.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.full?).to be(true)
      end
    end

    it "ignores deleted source files (nothing on disk to scan)" do
      project("spec/a_spec.rb" => "RSpec.describe Invoice do; end\n") do |root|
        delta = described_class.compute(
          old_digests: { "lib/invoice.rb" => "x" }, new_digests: {},
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.rerun_spec_files).to eq([])
      end
    end

    it "warns when the reference scan trips the full-run fallback (never silent)" do
      project(
        "lib/invoice.rb" => "class Invoice; end\n",
        "spec/a_spec.rb" => "RSpec.describe Invoice do; end\n",
        "spec/b_spec.rb" => "RSpec.describe Invoice do; end\n"
      ) do |root|
        expect do
          described_class.compute(
            old_digests: { "lib/invoice.rb" => "x" }, new_digests: { "lib/invoice.rb" => "y" },
            coverage_map: coverage_map({}), root: root
          )
        end.to output(/constant-reference scan matched 2 of 2 spec files.*falling back to full baseline/)
          .to_stderr
      end
    end

    it "does not blow up incremental mode for common leaf names or ubiquitous namespace tokens" do
      # DefinedConstants (Task 8) emits only "MyApp::Config" here: neither the
      # bare leaf "Config" nor the pure wrapper "MyApp" is matched. In a
      # namespaced app every spec mentions the top module, so matching either
      # token would trip the full-run fallback on every edit.
      project(
        "lib/my_app/config.rb" => "module MyApp; class Config; end; end\n",
        "spec/a_spec.rb" => "RSpec.describe \"a\" do; end # bare Config and MyApp mentioned\n",
        "spec/b_spec.rb" => "RSpec.describe \"b\" do; end # bare Config and MyApp mentioned\n",
        "spec/c_spec.rb" => "RSpec.describe MyApp::Config do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: { "lib/my_app/config.rb" => "x" },
          new_digests: { "lib/my_app/config.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.full?).to be(false)
        expect(delta.rerun_spec_files).to eq(["spec/c_spec.rb"])
      end
    end

    it "does not scan a deleted source file even when it still exists on disk" do
      project(
        "lib/invoice.rb" => "class Invoice; def total; 1; end; end\n",
        "spec/invoice_shared_spec.rb" => "RSpec.describe Invoice do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: { "lib/invoice.rb" => "x" }, new_digests: {},
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.rerun_spec_files).to eq([])
        expect(delta.drop_source_files).to eq([File.join(root, "lib/invoice.rb")])
      end
    end

    it "scans nothing when the changed source file defines no constants" do
      project(
        "lib/plain.rb" => "PLAIN = 1\n",
        "spec/plain_shared_spec.rb" => "RSpec.describe Object do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: { "lib/plain.rb" => "x" }, new_digests: { "lib/plain.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.full?).to be(false)
        expect(delta.rerun_spec_files).to eq([])
      end
    end

    it "matches any one of several defined constants (alternation, not concatenation)" do
      project(
        "lib/pair.rb" => "class Invoice; end\nclass Widget; end\n",
        "spec/widget_only_spec.rb" => "RSpec.describe Widget do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: { "lib/pair.rb" => "x" }, new_digests: { "lib/pair.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.rerun_spec_files).to eq(["spec/widget_only_spec.rb"])
      end
    end

    it "escapes regex metachars from dynamic-namespace constant names (no false matches)" do
      # `class (a)::Baz` yields the raw slice "(a)::Baz" from DefinedConstants.
      # Unescaped, "(a)" is a capture group and the pattern matches the literal
      # text "a::Baz" — selecting a spec that never references the defined
      # constant. Escaped, it only matches the literal "(a)::Baz".
      expect(ActiveMutator::DefinedConstants.in_source("class (a)::Baz; def x; 1; end; end\n"))
        .to eq(["(a)::Baz"])
      project(
        "lib/baz.rb" => "class (a)::Baz; def x; 1; end; end\n",
        "spec/plain_spec.rb" => "RSpec.describe a::Baz do; end\n",
        "spec/other_spec.rb" => "RSpec.describe Object do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: { "lib/baz.rb" => "x" }, new_digests: { "lib/baz.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.full?).to be(false)
        expect(delta.rerun_spec_files).to eq([])
      end
    end

    it "keeps a partial re-run (no fallback) at exactly the half-of-all-specs boundary" do
      project(
        "lib/invoice.rb" => "class Invoice; end\n",
        "spec/a_spec.rb" => "RSpec.describe Invoice do; end\n",
        "spec/b_spec.rb" => "RSpec.describe Invoice do; end\n",
        "spec/c_spec.rb" => "RSpec.describe Object do; end\n",
        "spec/d_spec.rb" => "RSpec.describe Object do; end\n"
      ) do |root|
        delta = described_class.compute(
          old_digests: { "lib/invoice.rb" => "x" }, new_digests: { "lib/invoice.rb" => "y" },
          coverage_map: coverage_map({}), root: root
        )
        expect(delta.full?).to be(false)
        expect(delta.rerun_spec_files).to eq(["spec/a_spec.rb", "spec/b_spec.rb"])
      end
    end
  end

  describe "spec_paths" do
    it "classifies files under a custom spec path as spec files" do
      recs = { "./test/foo_spec.rb[1:1]" => [["/proj/lib/a.rb", 3]] }
      delta = described_class.compute(
        old_digests: { "test/foo_spec.rb" => "a" },
        new_digests: { "test/foo_spec.rb" => "b" },
        coverage_map: coverage_map(recs), root: "/proj", spec_paths: ["test"]
      )
      expect(delta.rerun_spec_files).to eq(["test/foo_spec.rb"])
    end

    it "treats support dirs under custom spec paths as full triggers" do
      expect(described_class.full_trigger?("test/support/helpers.rb", spec_paths: ["test"])).to be true
      expect(described_class.full_trigger?("spec/support/helpers.rb", spec_paths: ["test"])).to be false
    end

    it "globs spec contents from every configured spec path" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "test"))
        FileUtils.mkdir_p(File.join(root, "engines/foo/spec"))
        File.write(File.join(root, "test/a_spec.rb"), "A")
        File.write(File.join(root, "engines/foo/spec/b_spec.rb"), "B")
        contents = described_class.spec_file_contents(root: root, spec_paths: ["test", "engines/foo/spec"])
        expect(contents.keys.map { |k| k.delete_prefix("#{root}/") })
          .to contain_exactly("test/a_spec.rb", "engines/foo/spec/b_spec.rb")
      end
    end

    it "recurses into nested spec directories, not just the top level" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "test/nested"))
        File.write(File.join(root, "test/nested/deep_spec.rb"), "D")
        contents = described_class.spec_file_contents(root: root, spec_paths: ["test"])
        expect(contents.keys.map { |k| k.delete_prefix("#{root}/") }).to eq(["test/nested/deep_spec.rb"])
      end
    end
  end
end
