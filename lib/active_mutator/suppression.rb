module ActiveMutator
  class Suppression
    RULES = %w[logging memo_guard visibility empty_guard message_string].freeze
    EMPTY_PREDICATES = %i[empty? nil? none? blank?].freeze
    LOG_NAMES = %i[warn puts].freeze
    LOGGER_BLOCK_NAMES = %i[debug info warn error fatal unknown].freeze
    VISIBILITY_NAMES = %i[private protected].freeze
    FLASH_KEYS = %w[notice alert].freeze

    Span = Data.define(:range, :rule)

    def self.from_config(config)
      new(
        skip: config.skip,
        ignore_operators: config.ignore.fetch(:operators),
        ignore_subjects: config.ignore.fetch(:subjects)
      )
    end

    def initialize(skip: [], ignore_operators: [], ignore_subjects: [])
      @rules = skip
      @ignore_operators = ignore_operators.map { |name| normalize_operator(name) }
      @ignore_subjects = ignore_subjects
    end

    def suppressed_spans(node)
      return [] if @rules.empty?

      spans = []
      walk_spans(node, spans)
      spans
    end

    def rule_for_edit(edit, subject, spans)
      return "ignore.subjects" if subject_ignored?(subject.name)
      return "ignore.operators" if operator_ignored?(edit.operator)

      spans.find { |span| span.range.begin <= edit.range.begin && edit.range.end <= span.range.end }&.rule
    end

    private

    def subject_ignored?(subject_name)
      @ignore_subjects.any? { |pattern| File.fnmatch?(pattern, subject_name, File::FNM_EXTGLOB) }
    end

    def operator_ignored?(operator_name)
      @ignore_operators.include?(normalize_operator(operator_name))
    end

    def normalize_operator(name)
      name.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
    end

    def walk_spans(node, spans)
      return if node.nil?

      rule_node, rule = matched_node(node)
      record_spans(rule_node, rule, spans) if rule
      node.compact_child_nodes.each { |child| walk_spans(child, spans) }
    end

    def record_spans(node, rule, spans)
      loc = node.location
      spans << Span.new(range: loc.start_offset...loc.end_offset, rule: rule)
      if node.is_a?(Prism::StringNode)
        cloc = node.content_loc
        spans << Span.new(range: cloc.start_offset...cloc.end_offset, rule: rule)
      end
      node.compact_child_nodes.each { |child| record_spans(child, rule, spans) }
    end

    def matched_node(node)
      case node
      when Prism::CallNode
        if enabled?("logging") && logging_call?(node)
          [node, "logging"]
        elsif enabled?("visibility") && visibility_call?(node)
          [node, "visibility"]
        elsif enabled?("message_string") && (str = message_call_string(node))
          [str, "message_string"]
        end
      when Prism::IfNode
        if enabled?("memo_guard") && memo_guard?(node)
          [node, "memo_guard"]
        elsif enabled?("empty_guard") && empty_guard?(node)
          [node, "empty_guard"]
        end
      when Prism::AssocNode
        [str, "message_string"] if enabled?("message_string") && (str = assoc_message_string(node))
      end
    end

    def enabled?(rule)
      @rules.include?(rule)
    end

    def logging_call?(node)
      return true if rails_logger_chain?(node.receiver) && (node.block.nil? || LOGGER_BLOCK_NAMES.include?(node.name))
      return true if node.block.nil? && rails_error_receiver?(node.receiver)
      return true if (node.receiver.nil? || const_named?(node.receiver, "Kernel")) && LOG_NAMES.include?(node.name)

      stderr_receiver?(node.receiver)
    end

    def rails_logger_chain?(recv)
      return unless recv.is_a?(Prism::CallNode)
      return true if recv.name == :logger && const_named?(recv.receiver, "Rails")

      rails_logger_chain?(recv.receiver)
    end

    def rails_error_receiver?(recv)
      recv.is_a?(Prism::CallNode) && recv.name == :error && const_named?(recv.receiver, "Rails")
    end

    def stderr_receiver?(recv)
      (recv.is_a?(Prism::GlobalVariableReadNode) && recv.name == :$stderr) || const_named?(recv, "STDERR")
    end

    def visibility_call?(node)
      node.receiver.nil? && VISIBILITY_NAMES.include?(node.name) && node.arguments.nil? && node.block.nil?
    end

    def memo_guard?(node)
      return unless node.consequent.nil? && node.predicate.is_a?(Prism::DefinedNode)

      iv = node.predicate.value
      return unless iv.is_a?(Prism::InstanceVariableReadNode)

      ret = single_return(node)
      args = ret&.arguments&.arguments
      args&.size == 1 && args[0].is_a?(Prism::InstanceVariableReadNode) && args[0].name == iv.name
    end

    def empty_guard?(node)
      return unless node.consequent.nil? && empty_predicate?(node.predicate)

      ret = single_return(node)
      ret && empty_return?(ret)
    end

    def single_return(if_node)
      body = if_node.statements&.body
      body[0] if body&.size == 1 && body[0].is_a?(Prism::ReturnNode)
    end

    def empty_predicate?(pred)
      case pred
      when Prism::OrNode
        empty_predicate?(pred.left) && empty_predicate?(pred.right)
      when Prism::CallNode
        !pred.receiver.nil? && pred.arguments.nil? && pred.block.nil? && EMPTY_PREDICATES.include?(pred.name)
      end
    end

    def empty_return?(ret)
      return true if ret.arguments.nil?

      args = ret.arguments.arguments
      return unless args.size == 1

      arg = args[0]
      case arg
      when Prism::NilNode
        true
      when Prism::ArrayNode, Prism::HashNode
        arg.elements.empty?
      when Prism::CallNode
        arg.name == :new && arg.arguments.nil? && arg.block.nil? && const_named?(arg.receiver, "Set")
      end
    end

    def message_call_string(node)
      args = node.arguments&.arguments
      return unless args

      if (node.receiver.nil? || const_named?(node.receiver, "Kernel")) && %i[raise fail].include?(node.name)
        positional = args.reject { |a| a.is_a?(Prism::KeywordHashNode) }
        target = positional.size == 1 ? positional[0] : positional[1]
        target if target.is_a?(Prism::StringNode)
      elsif node.name == :new && error_const?(node.receiver)
        args[0] if args[0].is_a?(Prism::StringNode)
      elsif node.name == :add && errors_receiver?(node.receiver)
        args[1].is_a?(Prism::StringNode) ? args[1] : keyword_message_string(args)
      elsif node.name == :[]= && flash_receiver?(node.receiver)
        args[1] if args[1].is_a?(Prism::StringNode)
      end
    end

    def keyword_message_string(args)
      kw = args.last
      return unless kw.is_a?(Prism::KeywordHashNode)

      assoc = kw.elements.find do |el|
        el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == "message"
      end
      assoc.value if assoc&.value.is_a?(Prism::StringNode)
    end

    def assoc_message_string(node)
      key = node.key
      return unless key.is_a?(Prism::SymbolNode) && FLASH_KEYS.include?(key.unescaped)

      node.value if node.value.is_a?(Prism::StringNode)
    end

    def errors_receiver?(recv)
      recv.is_a?(Prism::CallNode) && recv.name == :errors && recv.arguments.nil?
    end

    def flash_receiver?(recv)
      return unless recv.is_a?(Prism::CallNode) && recv.arguments.nil?

      (recv.name == :flash && recv.receiver.nil?) || (recv.name == :now && flash_call?(recv.receiver))
    end

    def flash_call?(recv)
      recv.is_a?(Prism::CallNode) && recv.name == :flash && recv.receiver.nil? && recv.arguments.nil?
    end

    def error_const?(recv)
      case recv
      when Prism::ConstantReadNode, Prism::ConstantPathNode
        recv.name.to_s.end_with?("Error")
      end
    end

    def const_named?(node, target)
      case node
      when Prism::ConstantReadNode
        node.name.to_s == target
      when Prism::ConstantPathNode
        node.parent.nil? && node.name.to_s == target
      end
    end
  end
end
