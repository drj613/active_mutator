module ActiveMutator
  class Engine
    def initialize(operators: Operators::Base.all, suppression: Suppression.new)
      @operators = operators
      @suppression = suppression
    end

    def analyze(subject, source: File.read(subject.file))
      result = Prism.parse(source)
      raise Error, "#{subject.file} no longer parses" unless result.success?

      return analyze_class_body(subject, source, result) if subject.class_body?

      def_node = find_node(result.value, subject.byte_range.begin, Prism::DefNode)
      raise Error, "subject not found: #{subject.name}" unless def_node

      partition_edits(subject, source, collect_edits(def_node), def_node.body) do |edit, original|
        build_mutation(subject, source, edit, original)
      end
    end

    private

    def analyze_class_body(subject, source, result)
      class_node = find_node(result.value, subject.byte_range.begin, Prism::ClassNode, Prism::ModuleNode)
      raise Error, "subject not found: #{subject.name}" unless class_node

      partition_edits(subject, source, collect_class_body_edits(class_node), class_node.body) do |edit, original|
        build_class_body_mutation(subject, source, edit, original)
      end
    end

    def partition_edits(subject, source, edits, target_node)
      spans = @suppression.suppressed_spans(target_node)
      invalid = 0
      mutations = []
      skipped = []
      edits.each do |edit|
        original = source.byteslice(edit.range)
        next if edit.replacement == original # no-op guard

        if (rule = @suppression.rule_for_edit(edit, subject, spans))
          skipped << suppressed_result(subject, source, edit, original, rule)
        else
          mutation, valid = yield edit, original
          invalid += 1 unless valid
          mutations << mutation if mutation
        end
      end
      Analysis.new(mutations: mutations, invalid_count: invalid, skipped: skipped)
    end

    def suppressed_result(subject, source, edit, original, rule)
      mutation = Mutation.new(
        subject: subject,
        edit: edit,
        original_snippet: original,
        line: source.byteslice(0, edit.range.begin).count("\n") + 1,
        mutated_file_source: nil,
        mutated_def_source: nil,
        mutated_def_line: nil
      )
      Result.new(mutation: mutation, status: :skipped, details: rule, rule: rule)
    end

    # Depth-first search for the node of one of `types` whose byte range starts
    # at `start_offset`. Def-level and class-body subject location share this;
    # only the node type(s) differ (DefNode vs Class/ModuleNode).
    def find_node(node, start_offset, *types)
      return node if types.any? { |t| node.is_a?(t) } && node.location.start_offset == start_offset

      node.compact_child_nodes.each do |child|
        found = find_node(child, start_offset, *types)
        return found if found
      end
      nil
    end

    # Class-level code only: defs, nested class/modules and `class << self`
    # bodies are owned by other subjects. Lambdas (scope bodies, if: procs) ARE
    # descended, as are the ActiveSupport::Concern DSL blocks (`included`,
    # `prepended`, `class_methods`) whose bodies re-run as class-level code in
    # the includer (issue #31). Every OTHER block (association extensions,
    # custom DSLs that run in an unknown context) stays pruned — mutating those
    # risks false survivors. Edits that would delete a whole owned statement
    # (StatementDeletion sees the enclosing StatementsNode) are discarded.
    # Owned ranges are collected recursively while walking, not just from the
    # class body's direct children: a def can nest inside class-level control
    # flow (`if`/`unless`/`begin`), and deleting it there is equally out of
    # scope.
    def collect_class_body_edits(class_node)
      owned = []
      edits = []
      class_walk(class_node.body, owned) do |node|
        @operators.each do |op|
          edits.concat(op.edits(node))
        rescue StandardError => e
          raise Error, "operator #{op.class.name} failed on #{node.class.name}: #{e.message}"
        end
      end
      edits.reject { |e| owned.include?(e.range) }
    end

    def owned_statement?(node) = ClassShape.owned_by_other_subject?(node)

    def concern_dsl_block?(node) = ClassShape.concern_dsl_block?(node)

    # No nil guard needed (unlike #walk): the entry node is the class body's
    # StatementsNode, guaranteed present for a class-body subject, and
    # compact_child_nodes never yields nil.
    def class_walk(node, owned, &blk)
      if owned_statement?(node)
        owned << (node.location.start_offset...node.location.end_offset)
      elsif node.is_a?(Prism::BlockNode)
        # Pruned: a block's run-time context is unknown (see collect comment).
      elsif concern_dsl_block?(node)
        # The concern call node itself is not yielded: the whole-block deletion
        # edit already comes from the enclosing StatementsNode, and no operator
        # targets a bare receiverless call.
        concern_walk(node.block.body, owned, &blk)
      else
        yield node
        node.compact_child_nodes.each { |child| class_walk(child, owned, &blk) }
      end
    end

    # Inside a concern block, defs are subjects of their own (SubjectFinder
    # emits them; mirrors ClassShape.concern_dsl_block?), so they are owned
    # here. Everything else mutates like the def-level #walk, including the
    # interior of nested blocks, exactly as before defs got their own subjects.
    def concern_walk(node, owned, &blk)
      return if node.nil?

      if node.is_a?(Prism::DefNode)
        owned << (node.location.start_offset...node.location.end_offset)
      elsif ClassShape.concern_def_boundary?(node)
        walk(node, &blk)
      else
        yield node
        node.compact_child_nodes.each { |child| concern_walk(child, owned, &blk) }
      end
    end

    # The mutant is the whole file. The def-shaped fields are filled with the
    # file source so the Mutation shape stays uniform; Worker routes
    # class-body mutants through ClosureReload (whole-file re-eval), never
    # through Inserter's class_eval.
    def build_class_body_mutation(subject, source, edit, original)
      mutated = Splicer.apply(source, [edit])
      parsed = Prism.parse(mutated)
      return [nil, false] unless parsed.success?
      return [nil, false] unless find_node(parsed.value, subject.byte_range.begin, Prism::ClassNode, Prism::ModuleNode)

      [Mutation.new(
        subject: subject,
        edit: edit,
        original_snippet: original,
        line: source.byteslice(0, edit.range.begin).count("\n") + 1,
        mutated_file_source: mutated,
        mutated_def_source: mutated,
        mutated_def_line: 1
      ), true]
    end

    def collect_edits(def_node)
      edits = []
      walk(def_node.body) do |node|
        @operators.each do |op|
          edits.concat(op.edits(node))
        rescue StandardError => e
          # Fail loud but attributed: a buggy (likely third-party) operator
          # should point at itself, not surface as a bare crash mid-analysis.
          raise Error, "operator #{op.class.name} failed on #{node.class.name}: #{e.message}"
        end
      end
      edits
    end

    def walk(node, &blk)
      return if node.nil?
      # Descend into nested DefNodes rather than treating them as separate
      # subjects. Giving a nested def its own subject identity is a trap:
      # every call of the outer method re-executes the nested `def`, which
      # would silently revert a directly-inserted mutant mid-run (phantom
      # survivors). Instead we mutate the nested body as part of the outer
      # def's re-evaled source. (SubjectFinder still emits no subject for
      # nested defs.) walk is called as walk(def_node.body), so the outer
      # DefNode itself never passes through here.

      yield node
      node.compact_child_nodes.each { |child| walk(child, &blk) }
    end

    # Returns [mutation_or_nil, valid_boolean].
    # valid=true with nil mutation means "skipped no-op", which is not an error.
    def build_mutation(subject, source, edit, original)
      mutated = Splicer.apply(source, [edit])
      parsed = Prism.parse(mutated)
      return [nil, false] unless parsed.success?

      new_def = find_node(parsed.value, subject.byte_range.begin, Prism::DefNode)
      return [nil, false] unless new_def

      [Mutation.new(
        subject: subject,
        edit: edit,
        original_snippet: original,
        line: source.byteslice(0, edit.range.begin).count("\n") + 1,
        mutated_file_source: mutated,
        mutated_def_source: new_def.slice,
        mutated_def_line: new_def.location.start_line
      ), true]
    end
  end
end
