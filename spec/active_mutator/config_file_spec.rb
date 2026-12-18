require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe ActiveMutator::ConfigFile do
  let(:root) { Dir.mktmpdir }
  after { FileUtils.remove_entry(root) }

  def write_config(yaml)
    File.write(File.join(root, ".active_mutator.yml"), yaml)
  end

  it "returns an empty hash when no config file exists" do
    expect(described_class.load(root)).to eq({})
  end

  it "loads recognized keys as symbol-keyed options" do
    write_config(<<~YAML)
      jobs: 4
      format: stryker-json
      timeout_factor: 6.5
      timeout_floor: 5
      browser_boot_seconds: 20
      fail_at: 90
      exclude:
        - lib/generated
      serial_patterns:
        - spec/system/
      requires:
        - config/boot.rb
      preload_helper: spec/fast_helper.rb
    YAML
    expect(described_class.load(root)).to eq(
      jobs: 4, format: :stryker_json, timeout_factor: 6.5, timeout_floor: 5.0,
      browser_boot_seconds: 20.0, fail_at: 90.0, exclude: ["lib/generated"],
      serial_patterns: ["spec/system/"], requires: ["config/boot.rb"],
      preload_helper: "spec/fast_helper.rb"
    )
  end

  it "loads the operators key" do
    write_config("operators:\n  - ops/custom.rb\n")
    expect(described_class.load(root)).to eq(operators: ["ops/custom.rb"])
  end

  it "accepts spec_paths as a string list" do
    write_config("spec_paths:\n  - engines/foo/spec\n  - test\n")
    expect(described_class.load(root)[:spec_paths]).to eq(["engines/foo/spec", "test"])
  end

  it "rejects an empty spec_paths list" do
    write_config("spec_paths: []\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /\.active_mutator\.yml: spec_paths must not be empty/)
  end

  it "raises when spec_paths is not a list" do
    write_config("spec_paths: spec\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /spec_paths must be a list of strings/)
  end

  it "raises when spec_paths contains non-strings" do
    write_config("spec_paths:\n  - 42\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /spec_paths must be a list of strings/)
  end

  it "accepts adaptive_timeout: false" do
    write_config("adaptive_timeout: false\n")
    expect(described_class.load(root)[:adaptive_timeout]).to be false
  end

  it "accepts adaptive_timeout: true" do
    write_config("adaptive_timeout: true\n")
    expect(described_class.load(root)[:adaptive_timeout]).to be true
  end

  it "rejects a non-boolean adaptive_timeout" do
    write_config("adaptive_timeout: nope\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /adaptive_timeout must be true or false/)
  end

  it "maps preload_helper: false to :none" do
    write_config("preload_helper: false\n")
    expect(described_class.load(root)).to eq(preload_helper: :none)
  end

  it "raises on unknown keys" do
    write_config("job: 4\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /unknown config key: job/)
  end

  it "raises on wrong types" do
    write_config("jobs: fast\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /jobs/)
  end

  it "raises when a number key is not numeric" do
    write_config("timeout_factor: fast\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /timeout_factor must be a number/)
  end

  it "raises when fail_at is not numeric" do
    write_config("fail_at: fast\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /fail_at must be a number/)
  end

  it "raises when fail_at is outside 0..100" do
    write_config("fail_at: 150\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /fail_at must be within 0\.\.100/)
    write_config("fail_at: 100.5\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /fail_at must be within 0\.\.100/)
    write_config("fail_at: -0.5\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /fail_at must be within 0\.\.100/)
  end

  it "accepts fail_at at the range boundaries" do
    write_config("fail_at: 0\n")
    expect(described_class.load(root)).to eq(fail_at: 0.0)
    write_config("fail_at: 100\n")
    expect(described_class.load(root)).to eq(fail_at: 100.0)
    write_config("fail_at_covered: 85.5\n")
    expect(described_class.load(root)).to eq(fail_at_covered: 85.5)
  end

  it "lists the valid formats in the format error" do
    write_config("format: xml\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /terminal, json, stryker-json, github, markdown/)
  end

  it "raises when a list key is not a list" do
    write_config("exclude: lib/generated\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /exclude must be a list of strings/)
  end

  it "raises when a list key contains non-strings" do
    write_config("exclude:\n  - 42\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /exclude must be a list of strings/)
  end

  it "raises when preload_helper is neither a path nor false" do
    write_config("preload_helper: 3\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /preload_helper must be a path or false/)
  end

  it "raises on date-like scalars instead of crashing" do
    write_config("fail_at: 2020-01-01\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /\.active_mutator\.yml/)
  end

  it "allows YAML anchors and aliases" do
    write_config("serial_patterns: &sp [\"spec/system/\"]\nexclude: *sp\n")
    expect(described_class.load(root))
      .to eq(serial_patterns: ["spec/system/"], exclude: ["spec/system/"])
  end

  it "raises when the file is not a YAML mapping" do
    write_config("- just\n- a list\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /mapping/)
  end

  it "raises on unparseable YAML" do
    write_config("jobs: [unclosed\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /\.active_mutator\.yml/)
  end

  it "raises on an unhandled validator (internal bug guard)" do
    expect { described_class.coerce("x", :bogus, 1) }
      .to raise_error(ActiveMutator::Error, /unhandled validator bogus/)
  end

  it "treats an empty file as no config" do
    write_config("")
    expect(described_class.load(root)).to eq({})
  end

  it "accepts class_level and class_level_closure_cap" do
    write_config("class_level: false\nclass_level_closure_cap: 25\n")
    expect(described_class.load(root)).to eq(class_level: false, class_level_closure_cap: 25)
  end

  it "rejects a non-positive class_level_closure_cap" do
    write_config("class_level_closure_cap: 0\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /class_level_closure_cap must be >= 1/)
  end

  it "accepts a class_level_closure_cap of exactly 1 (the boundary)" do
    write_config("class_level_closure_cap: 1\n")
    expect(described_class.load(root)).to eq(class_level_closure_cap: 1)
  end

  it "rejects a non-integer class_level_closure_cap" do
    write_config("class_level_closure_cap: 1.5\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /class_level_closure_cap must be an integer/)
  end

  it "rejects a string_list containing a non-string" do
    write_config("requires:\n  - ok.rb\n  - 1\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /requires must be a list of strings/)
  end

  it "reads max_rss as a size string or plain MB, in kB, and rejects anything else" do
    write_config("max_rss: 6G\n")
    expect(described_class.load(root)).to eq(max_rss: 6 * 1024 * 1024)
    write_config("max_rss: 6144\n")
    expect(described_class.load(root)).to eq(max_rss: 6144 * 1024)
    write_config("max_rss: [6G]\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, ".active_mutator.yml: max_rss must be a size like 6G, 6144M, or 6144 (MB)")
  end

  it "accepts a positive sample_interval and rejects zero or a non-number" do
    write_config("sample_interval: 2\n")
    expect(described_class.load(root)).to eq(sample_interval: 2.0)
    write_config("sample_interval: 0\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, ".active_mutator.yml: sample_interval must be > 0")
    write_config("sample_interval: soon\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, ".active_mutator.yml: sample_interval must be a number")
  end

  it "accepts a string events_file and rejects anything else" do
    write_config("events_file: tmp/run.ndjson\n")
    expect(described_class.load(root)).to eq(events_file: "tmp/run.ndjson")
    write_config("events_file: 3\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, ".active_mutator.yml: events_file must be a string")
  end

  it "accepts valid skip rules and ignore config, rejecting invalid types or unknown entries" do
    write_config(<<~YAML)
      skip:
        - logging
        - memo_guard
        - visibility
        - empty_guard
        - message_string
      ignore:
        operators: [literal]
        subjects: ["*Helper#*_label"]
    YAML
    expect(described_class.load(root)).to eq(
      skip: %w[logging memo_guard visibility empty_guard message_string],
      ignore: { operators: ["literal"], subjects: ["*Helper#*_label"] }
    )

    write_config("ignore:\n  operators: [literal]\n")
    expect(described_class.load(root)).to eq(ignore: { operators: ["literal"], subjects: [] })

    write_config("skip: logging\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /skip must be a list of strings/)

    write_config("skip:\n  - bogus\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /unknown skip rule: bogus \(known: logging, memo_guard, visibility, empty_guard, message_string\)/)

    write_config("ignore: [literal]\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /ignore must be a mapping/)

    write_config("ignore:\n  files: [a]\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /unknown ignore key: files/)

    write_config("ignore:\n  operators: literal\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /ignore\.operators must be a list of strings/)

    write_config("ignore:\n  subjects: foo\n")
    expect { described_class.load(root) }
      .to raise_error(ActiveMutator::Error, /ignore\.subjects must be a list of strings/)
  end

  it "accepts max_mutants, max_per_file, max_per_line, and seed" do
    write_config("max_mutants: 30\nmax_per_file: 7\nmax_per_line: 1\nseed: 9\n")
    expect(described_class.load(root)).to eq(max_mutants: 30, max_per_file: 7, max_per_line: 1, seed: 9)

    write_config("max_per_file: 0\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /max_per_file must be >= 1/)
    write_config("max_per_line: 0\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /max_per_line must be >= 1/)
    write_config("seed: nope\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /seed must be an integer/)
  end

  it "accepts markdown_per_file as a positive integer" do
    write_config("markdown_per_file: 12\nformat: markdown\n")
    expect(described_class.load(root)).to eq(markdown_per_file: 12, format: :markdown)
    write_config("markdown_per_file: 0\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /markdown_per_file must be >= 1/)
  end

  it "rejects a non-boolean class_level" do
    write_config("class_level: 1\n")
    expect { described_class.load(root) }.to raise_error(ActiveMutator::Error, /class_level must be true or false/)
  end
end
