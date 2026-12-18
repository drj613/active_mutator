require "yaml"

module ActiveMutator
  # Project config file, layered UNDER CLI flags: CLI.parse seeds its option
  # defaults from this before OptionParser runs, so any flag given on the
  # command line wins. Strict on unknown keys and types — a typo silently
  # ignored would be a config that silently doesn't apply.
  class ConfigFile
    FILENAME = ".active_mutator.yml"

    FORMATS = %w[terminal json stryker-json github markdown].freeze

    KEYS = {
      "jobs" => :integer,
      "format" => :format,
      "markdown_per_file" => :positive_integer,
      "timeout_factor" => :number,
      "timeout_floor" => :number,
      "browser_boot_seconds" => :number,
      "fail_at" => :score,
      "fail_at_covered" => :score,
      "exclude" => :string_list,
      "max_mutants" => :positive_integer,
      "max_per_file" => :positive_integer,
      "max_per_line" => :positive_integer,
      "seed" => :integer,
      "serial_patterns" => :string_list,
      "spec_paths" => :nonempty_string_list,
      "requires" => :string_list,
      "operators" => :string_list,
      "skip" => :skip_rules,
      "ignore" => :ignore_map,
      "preload_helper" => :preload_helper,
      "adaptive_timeout" => :boolean,
      "class_level" => :boolean,
      "class_level_closure_cap" => :positive_integer,
      "allow_empty" => :boolean,
      "diagnostics" => :boolean,
      "events_file" => :string,
      "sample_interval" => :positive_number,
      "max_rss" => :size
    }.freeze

    def self.load(root)
      path = File.join(root, FILENAME)
      return {} unless File.exist?(path)

      data = parse(path)
      return {} if data.nil?
      raise Error, "#{FILENAME}: top level must be a mapping" unless data.is_a?(Hash)

      data.to_h do |key, value|
        validator = KEYS[key]
        raise Error, "#{FILENAME}: unknown config key: #{key}" unless validator

        [key.to_sym, coerce(key, validator, value)]
      end
    end

    def self.parse(path)
      YAML.safe_load_file(path, aliases: true)
    rescue Psych::Exception => e
      raise Error, "#{FILENAME}: #{e.message}"
    end

    def self.coerce(key, validator, value)
      case validator
      when :integer
        raise Error, "#{FILENAME}: #{key} must be an integer" unless value.is_a?(Integer)
        value
      when :positive_integer
        raise Error, "#{FILENAME}: #{key} must be an integer" unless value.is_a?(Integer)
        raise Error, "#{FILENAME}: #{key} must be >= 1" unless value >= 1
        value
      when :number
        raise Error, "#{FILENAME}: #{key} must be a number" unless value.is_a?(Numeric)
        value.to_f
      when :positive_number
        raise Error, "#{FILENAME}: #{key} must be a number" unless value.is_a?(Numeric)
        raise Error, "#{FILENAME}: #{key} must be > 0" unless value.positive?
        value.to_f
      when :score
        raise Error, "#{FILENAME}: #{key} must be a number" unless value.is_a?(Numeric)
        raise Error, "#{FILENAME}: #{key} must be within 0..100" unless (0..100).cover?(value)
        value.to_f
      when :format
        unless FORMATS.include?(value)
          raise Error, "#{FILENAME}: format must be one of #{FORMATS.join(", ")}"
        end
        value.tr("-", "_").to_sym
      when :string
        raise Error, "#{FILENAME}: #{key} must be a string" unless value.is_a?(String)
        value
      when :string_list
        unless value.is_a?(Array) && value.all?(String)
          raise Error, "#{FILENAME}: #{key} must be a list of strings"
        end
        value
      when :nonempty_string_list
        unless value.is_a?(Array) && value.all?(String)
          raise Error, "#{FILENAME}: #{key} must be a list of strings"
        end
        raise Error, "#{FILENAME}: #{key} must not be empty" if value.empty?
        value
      when :boolean
        unless [true, false].include?(value)
          raise Error, "#{FILENAME}: #{key} must be true or false"
        end
        value
      when :size
        kb = MemoryCeiling.parse_kb(value)
        raise Error, "#{FILENAME}: #{key} must be a size like 6G, 6144M, or 6144 (MB)" unless kb

        kb
      when :preload_helper
        return :none if value == false
        raise Error, "#{FILENAME}: preload_helper must be a path or false" unless value.is_a?(String)
        value
      when :skip_rules
        coerce(key, :string_list, value).each do |rule|
          next if Suppression::RULES.include?(rule)

          raise Error, "#{FILENAME}: unknown skip rule: #{rule} (known: #{Suppression::RULES.join(", ")})"
        end
      when :ignore_map
        raise Error, "#{FILENAME}: ignore must be a mapping" unless value.is_a?(Hash)

        value.each_key do |k|
          next if %w[operators subjects].include?(k)

          raise Error, "#{FILENAME}: unknown ignore key: #{k}"
        end
        {
          operators: coerce("ignore.operators", :string_list, value.fetch("operators", [])),
          subjects: coerce("ignore.subjects", :string_list, value.fetch("subjects", []))
        }
      else
        raise Error, "unhandled validator #{validator}"
      end
    end
  end
end
