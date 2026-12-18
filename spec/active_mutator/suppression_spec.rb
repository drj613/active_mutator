require "tmpdir"

RSpec.describe ActiveMutator::Suppression do
  def analyze(source, skip: [], ignore_operators: [], ignore_subjects: [], subject_index: 0)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "code.rb")
      File.write(file, source)
      subject_ = ActiveMutator::SubjectFinder.call(file).fetch(subject_index)
      suppression = described_class.new(skip: skip, ignore_operators: ignore_operators,
                                        ignore_subjects: ignore_subjects)
      ActiveMutator::Engine.new(suppression: suppression).analyze(subject_)
    end
  end

  it "exposes RULES, keeps matching helpers private, and skips AST walking when no skip rules are active" do
    expect(described_class::RULES).to eq(%w[logging memo_guard visibility empty_guard message_string])
    suppression = described_class.new
    expect(suppression).not_to respond_to(:walk_spans)

    node = instance_double(Prism::StatementsNode)
    expect(node).not_to receive(:compact_child_nodes)
    expect(suppression.suppressed_spans(node)).to eq([])
  end

  it "skips nothing when skip is empty and isolates each rule when enabled singly" do
    src = <<~RUBY
      class Sample
        private
        def run(ids)
          Rails.logger.info("hi")
          return @x if defined?(@x)
          return [] if ids.empty?
          raise Error, "boom"
          redirect_to root_path, notice: "ok"
        end
      end
    RUBY

    expect(analyze(src, skip: [], subject_index: 0).skipped).to be_empty
    expect(analyze(src, skip: [], subject_index: 1).skipped).to be_empty

    {
      "visibility" => [true, false],
      "logging" => [false, true],
      "memo_guard" => [false, true],
      "empty_guard" => [false, true],
      "message_string" => [false, true]
    }.each do |rule, (hits_body, hits_run)|
      body = analyze(src, skip: [rule], subject_index: 0)
      run = analyze(src, skip: [rule], subject_index: 1)
      expect(body.skipped.map(&:rule)).to eq(hits_body ? [rule] : [])
      if hits_run
        expect(run.skipped.map(&:rule).uniq).to eq([rule])
        expect(run.mutations.size).to be >= 3
      else
        expect(run.skipped).to be_empty
      end
    end
  end

  it "builds from Config" do
    cfg = ActiveMutator::CLI.parse([]).with(skip: ["logging"],
                                            ignore: { operators: ["literal"], subjects: ["Foo#*"] })
    suppression = described_class.from_config(cfg)
    edit = ActiveMutator::Edit.new(range: 0...1, replacement: '""', description: "d", operator: "Literal")
    subj = ActiveMutator::Subject.new(name: "Foo#bar", file: "a.rb", byte_range: 0...1,
                                      line_range: 1..1, constant_scope: "Foo", kind: :instance)
    expect(suppression.rule_for_edit(edit, subj, [])).to eq("ignore.subjects")
  end

  it "handles empty method bodies cleanly when skip rules are active" do
    analysis = analyze("class A\n  def empty\n  end\nend\n", skip: ["logging"])
    expect(analysis.mutations).to be_empty
    expect(analysis.skipped).to be_empty
  end

  describe "logging rule" do
    it "skips Rails.logger, ::Rails.logger, Rails.error, warn, puts, Kernel.warn, $stderr, and STDERR, but not unrelated calls" do
      src = <<~RUBY
        class Service
          def call
            Rails.logger.info("x")
            Rails.logger.custom_log("custom_no_block")
            Rails.logger.debug { "lazy \#{7 + 8}" }
            Rails.logger.info(<<~LOG)
              hi \#{x + 9}
            LOG
            Rails.logger.tagged("req") { charge(88) }
            ::Rails.logger.tagged("req").warn("y")
            Rails.error.report(StandardError.new("e"))
            warn("w")
            puts("p")
            Kernel.warn("kw")
            $stderr.puts("err")
            STDERR.write("s")
            ::STDERR.puts("s2")
            logger = build_logger
            Rails.error.handle { compute }
            Rails.other.report("not_error")
            foo.error.report("other_err")
            Foo::Rails.logger.info("custom")
            Foo::STDERR.puts("custom_stderr")
            ::Other.warn("top_const")
            Kernel.exit(0)
            $stdout.puts("out")
            mailer.puts("m")
            Rails.logger = custom_logger
            compute("done")
            logger
          end
        end
      RUBY

      analysis = analyze(src, skip: ["logging"])
      skipped_descs = analysis.skipped.map { |r| r.mutation.description }
      live_descs = analysis.mutations.map(&:description)

      expect(analysis.skipped.map(&:rule).uniq).to eq(["logging"])
      expect(skipped_descs).to include(
        'delete `Rails.logger.info("x")`',
        'delete `Rails.logger.custom_log("custom_no_block")`',
        "replace `7` with `0`",
        "replace `9` with `0`",
        'delete `::Rails.logger.tagged("req").warn("y")`',
        'delete `Rails.error.report(StandardError.new("e"))`',
        'delete `warn("w")`',
        'delete `puts("p")`',
        'delete `Kernel.warn("kw")`',
        'delete `$stderr.puts("err")`',
        'delete `STDERR.write("s")`',
        'delete `::STDERR.puts("s2")`'
      )
      expect(live_descs).to include(
        "delete `logger = build_logger`",
        "delete `Rails.error.handle { compute }`",
        'delete `Rails.other.report("not_error")`',
        'delete `foo.error.report("other_err")`',
        'delete `Foo::Rails.logger.info("custom")`',
        'delete `Foo::STDERR.puts("custom_stderr")`',
        'delete `::Other.warn("top_const")`',
        "delete `Kernel.exit(0)`",
        'delete `$stdout.puts("out")`',
        'delete `mailer.puts("m")`',
        "delete `Rails.logger = custom_logger`",
        "replace `88` with `0`",
        'delete `compute("done")`'
      )
    end
  end

  describe "memo_guard rule" do
    it "skips return @x if defined?(@x) (and block form) while keeping mismatched or non-defined guards" do
      src = <<~RUBY
        class Cache
          def value
            return @x if defined?(@x)
            if defined?(@z)
              return @z
            end
            return @x if @x
            return @x if defined?(@@x)
            return @x if defined?(1)
            return @y if defined?(@x)
            return @x, 1 if defined?(@x)
            return if defined?(@x)
            return 1 if defined?(@x)
            if defined?(@u)
              @u
            end
            if defined?(@v)
              @v = 1
              return @v
            end
            if defined?(@w)
              return @w
            else
              99
            end
            @x = compute
          end
        end
      RUBY

      analysis = analyze(src, skip: ["memo_guard"])
      skipped_descs = analysis.skipped.map { |r| r.mutation.description }
      live_descs = analysis.mutations.map(&:description)

      expect(analysis.skipped.map(&:rule).uniq).to eq(["memo_guard"])
      expect(skipped_descs).to include("delete `return @x if defined?(@x)`", "unwrap `return`")
      expect(skipped_descs.any? { |d| d.include?("return @z") || d == "force condition to `true`" }).to be(true)
      expect(live_descs).to include(
        "delete `return @x if @x`",
        "delete `return @x if defined?(@@x)`",
        "delete `return @x if defined?(1)`",
        "delete `return @y if defined?(@x)`",
        "delete `return @x, 1 if defined?(@x)`",
        "delete `return if defined?(@x)`",
        "delete `return 1 if defined?(@x)`",
        "delete `@v = 1`",
        "replace `99` with `0`"
      )
    end
  end

  describe "visibility rule" do
    it "skips bare private/protected in a class body while keeping include, private :sym, self.private, private def, and blocks" do
      src = <<~RUBY
        class Account
          include Mixin
          acts_as_taggable
          private
          protected
          self.private
          private :secret
          private { 1 }
          def pub; 1; end
          private def helper; 2; end
          def secret; 3; end
        end
      RUBY

      analysis = analyze(src, skip: ["visibility"], subject_index: 0)
      skipped_descs = analysis.skipped.map { |r| r.mutation.description }
      live_descs = analysis.mutations.map(&:description)

      expect(analysis.skipped.map(&:rule).uniq).to eq(["visibility"])
      expect(skipped_descs).to contain_exactly("delete `private`", "delete `protected`")
      expect(live_descs).to include(
        "delete `include Mixin`",
        "delete `acts_as_taggable`",
        "delete `self.private`",
        "delete `private :secret`",
        "delete `private { 1 }`",
        "delete `private def helper; 2; end`"
      )
    end
  end

  describe "empty_guard rule" do
    it "skips empty-input early returns and keeps non-empty guards/returns" do
      src = <<~RUBY
        class Batch
          def run(ids)
            return [] if ids.empty?
            return {} if ids.nil?
            return nil if ids.none?
            return Set.new if ids.blank?
            return ::Set.new if ids.empty?
            return if ids.nil?
            return [] if ids.nil? || ids.empty?

            return [] if ids.size > 100
            return [] if ids.active?
            return [] if empty?
            return [] if ids.none? { |x| x > 0 }
            return [] if ids.empty?(1)
            return [] if ids.empty? || ready?
            return [] if ready? || ids.empty?
            return [1] if ids.empty?
            return { a: 1 } if ids.empty?
            return Set.new([1]) if ids.empty?
            return Set.new { 1 } if ids.empty?
            return Foo::Set.new if ids.empty?
            return ::Array.new if ids.empty?
            return Set.other if ids.empty?
            return 1 if ids.empty?
            return [], nil if ids.empty?
            if ids.empty?
              compute_something(42)
            end
            if ids.empty?
              a = 1
              return []
            end
            if ids.empty?
              return []
              after_return = 77
            end
            if ids.empty?
              return []
            else
              return [99]
            end
            work(ids)
          end
        end
      RUBY

      analysis = analyze(src, skip: ["empty_guard"])
      skipped_descs = analysis.skipped.map { |r| r.mutation.description }
      live_descs = analysis.mutations.map(&:description)

      expect(analysis.skipped.map(&:rule).uniq).to eq(["empty_guard"])
      expect(skipped_descs).to include(
        "delete `return [] if ids.empty?`",
        "delete `return {} if ids.nil?`",
        "delete `return nil if ids.none?`",
        "delete `return Set.new if ids.blank?`",
        "delete `return ::Set.new if ids.empty?`",
        "delete `return if ids.nil?`",
        "delete `return [] if ids.nil? || ids.empty?`"
      )
      expect(live_descs).to include(
        "delete `return [] if ids.size > 100`",
        "delete `return [] if ids.active?`",
        "delete `return [] if empty?`",
        "delete `return [] if ids.none? { |x| x > 0 }`",
        "delete `return [] if ids.empty?(1)`",
        "delete `return [] if ids.empty? || ready?`",
        "delete `return [] if ready? || ids.empty?`",
        "delete `return [1] if ids.empty?`",
        "delete `return { a: 1 } if ids.empty?`",
        "delete `return Set.new([1]) if ids.empty?`",
        "delete `return Set.new { 1 } if ids.empty?`",
        "delete `return Foo::Set.new if ids.empty?`",
        "delete `return ::Array.new if ids.empty?`",
        "delete `return Set.other if ids.empty?`",
        "delete `return 1 if ids.empty?`",
        "delete `return [], nil if ids.empty?`",
        "replace `42` with `0`",
        "delete `a = 1`",
        "delete `after_return = 77`",
        "replace `77` with `0`",
        "replace `99` with `0`"
      )
    end
  end

  describe "message_string rule" do
    it "skips message string literals while keeping raise/statement deletions, non-string args, and query strings" do
      src = <<~RUBY
        class OrdersController
          def create(order)
            raise Error, "no recipients"
            raise "bad input"
            raise "bad input", cause: err
            Kernel.fail("failed")
            raise Billing::ChargeError.new("declined")
            order.errors.add(:base, "invalid")
            errors.add(:base, :taken, **opts, "message" => "str_kw_key", count: 1, message: "already taken")
            errors.add(:base, <<~MSG, count: 66)
              multiline error
            MSG
            flash[:notice] = "Saved."
            flash.now[:alert] = "Problem"
            redirect_to root_path, notice: "Done", alert: "Warn"
            where(status: "errored")
            Arel.sql("MIN(id)")
            raise
            raise Error, 123
            Error.new(123)
            helper("not_raise_1", "not_raise_2")
            obj.raise("not_kernel")
            other.add(:base, "not_errors")
            [1].add(:base, "array_add_recv")
            order.errors.full_messages("not_add_1", "not_add_2")
            errors.add(:base)
            errors(1).add(:base, "errors_with_arg")
            errors.add(:base, :taken, other: "not_message")
            errors.add(:base, :taken, message: 123)
            flash[:notice] = 123
            flash.fetch(:notice, "not_aset")
            [][:notice] = "array_flash_recv"
            [].now[:notice] = "array_now_recv"
            flash.other[:notice] = "flash_other"
            flash(:x)[:notice] = "call_with_arg"
            obj.flash[:notice] = "recv_flash"
            flash.now(:x)[:notice] = "now_with_arg"
            obj.flash.now[:notice] = "recv_now"
            flash(:x).now[:notice] = "flash_arg_now"
            other.now[:notice] = "other_now"
            other_hash[:notice] = "not_flash"
            redirect_to root_path, notice: 123
            redirect_to root_path, "notice" => "str_assoc_key"
            User.new("not_error_const")
            Error.build("not_new")
            "bare".length
            foo = "done"
            foo
          end
        end
      RUBY

      analysis = analyze(src, skip: ["message_string"])
      skipped_snippets = analysis.skipped.map { |r| r.mutation.original_snippet }
      live_snippets = analysis.mutations.map(&:original_snippet)
      live_descs = analysis.mutations.map(&:description)

      expect(analysis.skipped.map(&:rule).uniq).to eq(["message_string"])
      expect(analysis.skipped.map { |r| r.mutation.description }).to include("empty heredoc body")
      expect(skipped_snippets).to contain_exactly(
        '"no recipients"', '"bad input"', '"bad input"', '"failed"', '"declined"',
        '"invalid"', '"already taken"', "      multiline error\n", '"Saved."', '"Problem"', '"Done"', '"Warn"'
      )
      expect(live_descs).to include('delete `raise Error, "no recipients"`')
      expect(live_snippets).to include(
        '"errored"', '"MIN(id)"', '"not_raise_2"', '"not_kernel"', '"not_errors"',
        '"array_add_recv"', '"not_add_2"', '"errors_with_arg"', '"str_kw_key"',
        '"not_message"', '"not_aset"', '"array_flash_recv"', '"array_now_recv"',
        '"flash_other"', '"call_with_arg"', '"recv_flash"', '"now_with_arg"',
        '"recv_now"', '"flash_arg_now"', '"other_now"', '"not_flash"',
        '"str_assoc_key"', '"not_error_const"', '"not_new"', '"bare"', '"done"', "123", "66"
      )
    end
  end

  describe "ignore.operators and ignore.subjects" do
    it "suppresses matching operators (snake_case multi-word or CamelCase) and subject globs" do
      src = <<~RUBY
        class Admin::OrdersHelper
          def status_label(x)
            y = x + 1
            return "ok" if y > 1
            "err"
          end
        end
      RUBY

      op_only = analyze(src, ignore_operators: ["literal"])
      expect(op_only.skipped.map(&:rule).uniq).to eq(["ignore.operators"])
      expect(op_only.mutations.map { |m| m.edit.operator }).not_to include("Literal")
      expect(op_only.mutations.map(&:description)).to include("replace `>` with `>=`")

      snake_multi = analyze(src, ignore_operators: ["statement_deletion"])
      expect(snake_multi.skipped.map(&:rule).uniq).to eq(["ignore.operators"])
      expect(snake_multi.mutations.map { |m| m.edit.operator }).not_to include("StatementDeletion")

      camel_multi = analyze(src, ignore_operators: ["StatementDeletion"])
      expect(camel_multi.skipped.map(&:rule).uniq).to eq(["ignore.operators"])
      expect(camel_multi.mutations.map { |m| m.edit.operator }).not_to include("StatementDeletion")

      subj_match = analyze(src, ignore_subjects: ["*Helper#*_label"])
      expect(subj_match.mutations).to be_empty
      expect(subj_match.skipped.map(&:rule).uniq).to eq(["ignore.subjects"])
    end
  end
end
