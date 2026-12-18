require "tmpdir"
require "stringio"

RSpec.describe ActiveMutator::Runner, "incremental cache" do
  around do |example|
    Dir.mktmpdir do |dir|
      @root = File.realpath(dir)
      FileUtils.mkdir_p(File.join(@root, "lib"))
      FileUtils.mkdir_p(File.join(@root, "spec"))
      @source = File.join(@root, "lib", "counter.rb")
      @spec = File.join(@root, "spec", "counter_spec.rb")
      File.write(@source, "class Counter\n  def count = 2\nend\n")
      File.write(@spec, "RSpec.describe(Counter) { it { expect(Counter.new.count).to eq(2) } }\n")
      Dir.chdir(@root) { example.run }
    end
  end

  before do
    @baseline_runs = 0
    allow(ActiveMutator::Baseline).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap do |baseline|
        allow(baseline).to receive(:run_rspec) do |path|
          @baseline_runs += 1
          id = "./spec/counter_spec.rb[1:1]"
          File.write(path, JSON.generate("version" => 2, "records" => { id => [[@source, 2]] },
                                         "times" => { id => 0.1 }))
          true
        end
      end
    end
    allow(ActiveMutator::Worker).to receive(:run) do |_mutation, ids, writer|
      writer.puts JSON.generate("status" => "killed", "killer" => ids.first)
    end
  end

  def run_incremental(events: ActiveMutator::Events.new, incremental: true, extra_flags: [])
    out = StringIO.new
    reporter = ActiveMutator::Reporter::Json.new(out: out)
    flags = ["--jobs", "1", *extra_flags]
    flags << "--incremental" if incremental
    config = ActiveMutator::CLI.parse(flags)
    expect(config.incremental).to eq(incremental)
    expect(described_class.new(config, events: events, reporter: reporter).call).to eq(0)
    JSON.parse(out.string)
  end

  it "carries verified verdicts on the next run without starting workers" do
    cold = run_incremental
    expect(cold.fetch("counts").fetch("killed")).to be_positive
    expect(cold.fetch("carried")).to eq(0)
    events = []
    bus = ActiveMutator::Events.new.subscribe { |event| events << event.type }
    warm = run_incremental(events: bus)

    expect(warm.fetch("counts")).to eq(cold.fetch("counts"))
    expect(warm.fetch("carried")).to eq(cold.fetch("counts").fetch("killed"))
    expect(warm.fetch("results")).to all(include("carried" => true, "seconds" => nil,
                                                 "killed_by" => ["./spec/counter_spec.rb[1:1]"]))
    expect(events).not_to include(:mutant_start)
  end

  it "reuses baseline coverage when toggling verdict reuse in either direction" do
    plain = run_incremental(incremental: false)
    expect(run_incremental.fetch("carried")).to eq(0)
    expect(run_incremental.fetch("carried")).to be_positive
    expect(run_incremental(incremental: false).fetch("counts")).to eq(plain.fetch("counts"))
    expect(@baseline_runs).to eq(1)
  end

  it "honors the setup snapshot taken before boot" do
    fixture = File.join(@root, "spec/input.txt")
    File.write(fixture, "initial setup")
    run_incremental
    cache = Dir.glob(File.join(@root, ".active_mutator", "verdicts", "*.json")).fetch(0)
    previous = File.read(cache)
    bus = ActiveMutator::Events.new.subscribe do |event|
      if event.type == :phase_end && event.fields[:phase] == :boot
        File.write(fixture, "changed during boot")
      end
    end

    expect(run_incremental(events: bus).fetch("carried")).to eq(0)
    expect(File.read(cache)).to eq(previous)
  end

  it "does not carry verdicts if planning changes a previously cached input" do
    run_incremental
    bus = ActiveMutator::Events.new.subscribe do |event|
      if event.type == :phase_end && event.fields[:phase] == :planning
        File.open(@source, "a") { |file| file.puts "# changed after planning" }
      end
    end

    expect(run_incremental(events: bus).fetch("carried")).to eq(0)
  end

  it "does not save a verdict when execution inputs change after workers start" do
    bus = ActiveMutator::Events.new.subscribe do |event|
      File.open(@source, "a") { |file| file.puts "# changed during mutation" } if event.type == :mutant_start
    end
    run_incremental(events: bus)

    expect(Dir.glob(File.join(@root, ".active_mutator", "verdicts", "*.json"))).to be_empty
    expect(run_incremental.fetch("carried")).to eq(0)
  end
  it "leaves previous verdicts intact if a reused runner skips cache reuse" do
    source = File.read(@source)
    drift = false
    bus = ActiveMutator::Events.new.subscribe do |event|
      if drift && event.type == :phase_end && event.fields[:phase] == :planning
        File.write(@source, source + "\n# temporary edit")
      end
      if drift && event.type == :phase_start && event.fields[:phase] == :mutating
        File.write(@source, source)
      end
    end
    config = ActiveMutator::CLI.parse(%w[--incremental --jobs 1])
    runner = described_class.new(config, events: bus, reporter: ActiveMutator::Reporter::Json.new(out: StringIO.new))
    expect(runner.call).to eq(0)
    drift = true
    expect(runner.call).to eq(0)
    expect(run_incremental.fetch("carried")).to be_positive
  end

  it "applies --max-mutants after verdict reuse so capped incremental runs resume" do
    scaler = File.join(@root, "lib", "scaler.rb")
    File.write(@source, "class Counter\n  def count(a, b)\n    a > 0 && b >= 2\n  end\nend\n")
    File.write(scaler, "class Scaler\n  def scale(x)\n    x >= 3\n  end\nend\n")
    id = "./spec/counter_spec.rb[1:1]"
    allow(ActiveMutator::Baseline).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap do |baseline|
        allow(baseline).to receive(:run_rspec) do |path|
          @baseline_runs += 1
          File.write(path, JSON.generate("version" => 2,
                                         "records" => { id => [[@source, 3], [scaler, 3]] },
                                         "times" => { id => 0.1 }))
          true
        end
      end
    end

    full = run_incremental(incremental: false)
    total = full.fetch("planned")
    expect(total).to be_between(7, 12)
    expect(full.fetch("counts").fetch("killed")).to eq(total)
    expect(full.fetch("capped")).to eq(0)

    starts1 = []
    bus1 = ActiveMutator::Events.new.subscribe { |event| starts1 << event.type if event.type == :mutant_start }
    run1 = run_incremental(events: bus1, extra_flags: %w[--max-mutants 6])
    expect(starts1.size).to eq(6)
    expect(run1.fetch("carried")).to eq(0)
    expect(run1.fetch("planned")).to eq(6)
    expect(run1.fetch("capped")).to eq(total - 6)
    expect(run1.fetch("capped_files").values.sum { |counts| counts.values.sum }).to eq(total - 6)

    starts2 = []
    bus2 = ActiveMutator::Events.new.subscribe { |event| starts2 << event.type if event.type == :mutant_start }
    run2 = run_incremental(events: bus2, extra_flags: %w[--max-mutants 6])
    expect(starts2.size).to eq(total - 6)
    expect(run2.fetch("carried")).to eq(6)
    expect(run2.fetch("planned")).to eq(total)
    expect(run2.fetch("capped")).to eq(0)
    expect(run2.fetch("capped_files")).to eq({})

    starts3 = []
    bus3 = ActiveMutator::Events.new.subscribe { |event| starts3 << event.type if event.type == :mutant_start }
    run3 = run_incremental(events: bus3, extra_flags: %w[--max-mutants 6])
    expect(starts3).to be_empty
    expect(run3.fetch("carried")).to eq(total)
    expect(run3.fetch("planned")).to eq(total)
    expect(run3.fetch("capped")).to eq(0)
    expect(run3.fetch("capped_files")).to eq({})
  end

  it "saves finished verdicts when an incremental run aborts mid-run so the next run carries them" do
    File.write(@source, "class Counter\n  def count(a, b)\n    a > 0 && b >= 2\n  end\nend\n")
    id = "./spec/counter_spec.rb[1:1]"
    allow(ActiveMutator::Baseline).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap do |baseline|
        allow(baseline).to receive(:run_rspec) do |path|
          @baseline_runs += 1
          File.write(path, JSON.generate("version" => 2, "records" => { id => [[@source, 3]] },
                                         "times" => { id => 0.1 }))
          true
        end
      end
    end

    abort_bus = ActiveMutator::Events.new
    seen = 0
    abort_config = ActiveMutator::CLI.parse(%w[--incremental --jobs 1])
    abort_runner = described_class.new(abort_config, events: abort_bus,
                                                     reporter: ActiveMutator::Reporter::Json.new(out: StringIO.new))
    abort_bus.subscribe do |event|
      if event.type == :mutant_end
        seen += 1
        abort_runner.instance_variable_get(:@abort).trip!(:sigterm) if seen == 2
      end
    end

    expect(abort_runner.call).to eq(143)
    expect(seen).to eq(2)

    warm = run_incremental
    expect(warm.fetch("carried")).to eq(2)
    expect(warm.fetch("planned")).to be > 2
  end

  it "steers capped incremental runs toward unseen mutants after a setup context change" do
    fixture = File.join(@root, "spec/input.txt")
    File.write(fixture, "initial setup")
    scaler = File.join(@root, "lib", "scaler.rb")
    File.write(@source, "class Counter\n  def count(a, b)\n    a > 0 && b >= 2\n  end\nend\n")
    File.write(scaler, "class Scaler\n  def scale(x)\n    x >= 3\n  end\nend\n")
    id = "./spec/counter_spec.rb[1:1]"
    allow(ActiveMutator::Baseline).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap do |baseline|
        allow(baseline).to receive(:run_rspec) do |path|
          @baseline_runs += 1
          File.write(path, JSON.generate("version" => 2,
                                         "records" => { id => [[@source, 3], [scaler, 3]] },
                                         "times" => { id => 0.1 }))
          true
        end
      end
    end

    full = run_incremental(incremental: false)
    all_ids = full.fetch("results").map { |r| r.fetch("id") }
    expect(all_ids.size).to be_between(7, 12)

    run1 = run_incremental(extra_flags: %w[--max-mutants 6])
    ids1 = run1.fetch("results").map { |r| r.fetch("id") }
    expect(ids1.size).to eq(6)
    expect(run1.fetch("capped")).to eq(all_ids.size - 6)

    # Setup change forces a new context hash (carried == 0)
    File.write(fixture, "changed setup")
    run2 = run_incremental(extra_flags: %w[--max-mutants 6])
    ids2 = run2.fetch("results").map { |r| r.fetch("id") }
    expect(run2.fetch("carried")).to eq(0)
    expect(ids2.size).to eq(6)
    expect((ids1 | ids2).sort).to eq(all_ids.sort)
  end
end
