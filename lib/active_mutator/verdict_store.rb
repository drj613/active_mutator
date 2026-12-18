require "digest"
require "fileutils"
require "json"

module ActiveMutator
  class VerdictStore
    STATUSES = { "killed" => :killed, "survived" => :survived }.freeze
    SCHEMA = 3
    DIRNAME = "verdicts"
    DURATION = /\A(\d+(?:\.\d+)?)([smhdw])\z/i
    DURATION_UNITS = { "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400, "w" => 604_800 }.freeze

    attr_reader :path, :context, :last_seen

    def self.context_for(inputs:, status_file: nil)
      fingerprint([inputs.setup(status_file: status_file), Operators::Base::REGISTRY.filter_map(&:name)])
    end

    def self.parse_duration(text)
      match = DURATION.match(text.to_s.strip)
      return unless match

      seconds = Float(match[1]) * DURATION_UNITS.fetch(match[2].downcase)
      seconds if seconds.positive?
    end

    def self.merge(out_path, in_paths)
      raise Error, "usage: active_mutator verdicts merge OUT IN..." if out_path.nil? || in_paths.empty?

      stores = input_paths(in_paths).map { |path| read_store!(path) }
      if out_path.end_with?(".json")
        raise Error, "no verdict stores found to merge" if stores.empty?
        if stores.map { |s| s.fetch("context") }.uniq.size > 1
          raise Error, "cannot merge verdict stores with different contexts into #{out_path}"
        end

        merged = merge_entries(stores)
        first = stores[0]
        write_store(out_path, context: first.fetch("context"), status_file: first["status_file"], entries: merged)
        return merged.size
      end

      FileUtils.mkdir_p(out_path)
      stores.group_by { |s| s.fetch("context") }.sum do |ctx, group|
        merged = merge_entries(group)
        write_store(File.join(out_path, "#{ctx}.json"),
                    context: ctx, status_file: group[0]["status_file"], entries: merged)
        merged.size
      end
    end

    def self.prune(config, older_than: nil, inputs: nil, now: Time.now.to_f)
      Runner.load_operators(config)
      inputs ||= RunInputs.new(config)
      cutoff = older_than ? now - older_than : nil
      dir = File.join(config.root, ".active_mutator", DIRNAME)
      legacy = File.join(config.root, ".active_mutator", "verdicts.json")
      paths = Dir.glob(File.join(dir, "*.json"))
      paths << legacy if File.exist?(legacy)

      removed_entries = 0
      removed_contexts = 0
      kept_entries = 0

      paths.each do |path|
        removed, kept, stale = prune_file(path, dir: dir, config: config, inputs: inputs, cutoff: cutoff)
        removed_entries += removed
        kept_entries += kept
        removed_contexts += 1 if stale
      end

      { entries_removed: removed_entries, contexts_removed: removed_contexts, entries_kept: kept_entries }
    end

    def self.input_paths(in_paths)
      in_paths.flat_map do |path|
        raise Error, "verdict store not found: #{path}" unless File.exist?(path)

        File.directory?(path) ? Dir.glob(File.join(path, "*.json")).sort : [path]
      end
    end

    def self.read_store!(path)
      data = JSON.parse(File.read(path))
      raise Error, "invalid verdict store: #{path}" unless valid_envelope?(data)

      data.fetch("entries").each do |key, entry|
        raise Error, "invalid verdict entry #{key} in #{path}" unless valid_store_entry?(entry)
      end
      data
    rescue SystemCallError, JSON::ParserError => e
      raise Error, "unreadable verdict store #{path}: #{e.message}"
    end

    def self.parse_json(path)
      JSON.parse(File.read(path))
    rescue SystemCallError, JSON::ParserError
      nil
    end

    def self.merge_entries(stores)
      merged = {}
      stores.each do |store|
        store.fetch("entries").each do |key, entry|
          merged[key] = pick_entry(merged[key], entry)
        end
      end
      merged
    end

    def self.pick_entry(existing, incoming)
      return incoming if !existing || incoming["updated_at"] >= existing["updated_at"]

      existing
    end

    def self.prune_file(path, dir:, config:, inputs:, cutoff:)
      data = parse_json(path)
      if valid_envelope?(data)
        expected = context_for(inputs: inputs, status_file: data["status_file"])
        if data["context"] == expected && path == File.join(dir, "#{expected}.json")
          entries = data["entries"]
          kept = entries.select do |_key, entry|
            valid_store_entry?(entry) && File.exist?(File.join(config.root, entry["file"])) &&
              (!cutoff || entry["updated_at"] >= cutoff)
          end
          removed = entries.size - kept.size
          write_store(path, context: expected, status_file: data["status_file"], entries: kept) if removed.positive?
          return [removed, kept.size, false]
        end
      end

      removed = data.is_a?(Hash) && data["entries"].is_a?(Hash) ? data["entries"].size : 0
      FileUtils.rm_f([path, "#{path}.lock"])
      [removed, 0, true]
    end

    def self.write_store(path, context:, status_file:, entries: nil)
      FileUtils.mkdir_p(File.dirname(path))
      AtomicFile.write(path) do
        payload = block_given? ? yield : entries
        JSON.generate(schema: SCHEMA, context: context, status_file: status_file, entries: payload)
      end
    end

    def self.valid_envelope?(data)
      data.is_a?(Hash) && data["schema"] == SCHEMA && data["context"].is_a?(String) &&
        /\A[\w-]+\z/.match?(data["context"]) && (data["status_file"].nil? || data["status_file"].is_a?(String)) &&
        data["entries"].is_a?(Hash)
    end

    def self.valid_store_entry?(entry)
      entry.is_a?(Hash) && entry["signature"].is_a?(String) && STATUSES.key?(entry["status"]) &&
        entry["killed_by"].is_a?(Array) && entry["killed_by"].all?(String) &&
        entry["passed"].is_a?(Hash) && entry["passed"].values.all?(String) &&
        entry["ignored"].is_a?(Array) && entry["ignored"].all?(String) &&
        entry["file"].is_a?(String) && entry["updated_at"].is_a?(Numeric)
    end

    def self.fingerprint(value)
      Digest::SHA256.hexdigest(JSON.generate(value))
    end
    private_class_method :input_paths, :read_store!, :parse_json, :merge_entries, :pick_entry,
                         :prune_file, :write_store, :valid_envelope?, :valid_store_entry?, :fingerprint

    def initialize(config, map, inputs:)
      @root = config.root
      @source_digests = inputs.source_digests
      @spec_digests = inputs.spec_digests(map)
      @status_file = map.status_file
      @context = self.class.context_for(inputs: inputs, status_file: @status_file)
      @path = File.join(@root, ".active_mutator", DIRNAME, "#{@context}.json")
      @records = map.records
      @digests = map.digests
      @dependencies = {}
      @class_body_context = fingerprint([@records.keys.sort, @digests.sort, @spec_digests.sort])
      @entries = read_entries
      @keys = {}.compare_by_identity
      @carried_at = {}.compare_by_identity
      @inconclusive = {}.compare_by_identity
      @last_seen = {}
    end

    def partition(items)
      pending = []
      carried = []
      items.each do |item|
        mutation = item.mutation
        key, signature, file = identity_and_signature(item)
        @keys[mutation] = [key, signature, file]
        entry = @entries[key]
        if valid_entry?(entry, signature)
          @carried_at[mutation] = entry["updated_at"]
          carried << Result.new(mutation: mutation, status: STATUSES.fetch(entry["status"]),
                                details: entry["details"], killed_by: entry["killed_by"],
                                passed: entry["passed"], ignored: entry["ignored"], carried: true)
        else
          pending << item
        end
      end
      record_prior_seen(pending)
      [pending, carried]
    end

    def discard(mutation)
      @inconclusive[mutation] = true
    end

    def save(results, prune:)
      by_mutation = {}.compare_by_identity
      results.each { |result| by_mutation[result.mutation] = result }
      now = Time.now.to_f
      updates = {}
      @keys.each do |mutation, (key, signature, file)|
        next unless (result = by_mutation[mutation])

        updates[key] = if signature && !@inconclusive[mutation] && STATUSES.value?(result.status)
                         { signature: signature, status: result.status, details: result.details,
                           killed_by: result.killed_by, passed: result.passed, ignored: result.ignored,
                           file: file, updated_at: @carried_at[mutation] || now }
                       end
      end
      self.class.send(:write_store, @path, context: @context, status_file: @status_file) do
        entries = prune ? {} : read_entries
        updates.each { |key, entry| entry ? entries[key] = entry : entries.delete(key) }
        entries
      end
    rescue SystemCallError
      nil
    end

    private

    def record_prior_seen(pending)
      seen = prior_updated_at
      pending.each do |item|
        mutation = item.mutation
        key, = @keys.fetch(mutation)
        ts = seen[key]
        @last_seen[mutation] = ts if ts
      end
    end

    def prior_updated_at
      seen = {}
      Dir.glob(File.join(File.dirname(@path), "*.json")).each do |path|
        next if path == @path

        data = self.class.send(:parse_json, path)
        next unless self.class.send(:valid_envelope?, data)

        data["entries"].each do |key, entry|
          next unless self.class.send(:valid_store_entry?, entry)

          ts = entry["updated_at"]
          prev = seen[key]
          seen[key] = prev ? [prev, ts].max : ts
        end
      end
      seen
    end

    def identity_and_signature(item)
      mutation = item.mutation
      subject = mutation.subject
      file = subject.file.delete_prefix("#{@root}/")
      edit = mutation.edit
      key = fingerprint([file, subject.name, subject.kind, subject.byte_range.begin,
                         edit.range.begin, edit.range.end, edit.replacement, edit.operator])
      specs = item.example_ids.map { |id| BaselineDelta.spec_file_of(id).delete_prefix("#{@root}/") }.uniq.sort
      source_digest = @source_digests[subject.file]
      spec_digests = @spec_digests.values_at(*specs)
      return [key, nil, file] unless source_digest && spec_digests.all?

      scope = @class_body_context if subject.class_body?
      ids = item.example_ids.sort
      dependencies = ids.map { |id| @dependencies[id] ||= dependency_fingerprint(id) }
      [key, fingerprint([source_digest, ids, spec_digests, scope, dependencies]), file]
    end

    def dependency_fingerprint(id)
      files = @records.fetch(id, []).map do |file, _|
        file.delete_prefix("#{@root}/")
      end.uniq.sort
      fingerprint(@digests.slice(*files))
    end

    def fingerprint(value)
      self.class.send(:fingerprint, value)
    end

    def read_entries
      data = JSON.parse(File.read(@path))
      return {} unless self.class.send(:valid_envelope?, data) && data["context"] == @context

      data["entries"]
    rescue SystemCallError, JSON::ParserError
      {}
    end

    def valid_entry?(entry, signature)
      self.class.send(:valid_store_entry?, entry) && entry["signature"] == signature
    end
  end
end
