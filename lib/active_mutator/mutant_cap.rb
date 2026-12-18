require "digest"
require "json"

module ActiveMutator
  class MutantCap
    Result = Data.define(:mutations, :dropped_by_file) do
      def dropped_total
        dropped_by_file.values.sum { |counts| counts.values.sum }
      end
    end

    def self.apply(mutations, fingerprints:, max_per_line: nil, max_per_file: nil, max_mutants: nil, seed: 0,
                   last_seen: {})
      new(fingerprints: fingerprints, max_per_line: max_per_line, max_per_file: max_per_file,
          max_mutants: max_mutants, seed: seed, last_seen: last_seen).apply(mutations)
    end

    def initialize(fingerprints:, max_per_line:, max_per_file:, max_mutants:, seed:, last_seen: {})
      @fingerprints = fingerprints
      @max_per_line = max_per_line
      @max_per_file = max_per_file
      @max_mutants = max_mutants
      @seed = seed
      @last_seen = last_seen
    end

    def apply(mutations)
      index_of = {}.compare_by_identity
      mutations.each_with_index { |m, i| index_of[m] = i }

      dropped = Hash.new { |h, k| h[k] = { "max_per_line" => 0, "max_per_file" => 0, "max_mutants" => 0 } }
      per_file = mutations.group_by { |m| @fingerprints.fetch(m).file }.to_h do |file, file_muts|
        file_muts = cap_by_line(file, file_muts, dropped) if @max_per_line
        file_muts = cap_by_file(file, file_muts, dropped) if @max_per_file
        [file, file_muts]
      end

      kept = @max_mutants ? cap_total(per_file, dropped) : per_file.each_value.flat_map { |ms| ms }
      kept = kept.sort_by { |m| index_of.fetch(m) }
      dropped_by_file = dropped.select { |_, counts| counts.values.sum.positive? }
      Result.new(mutations: kept, dropped_by_file: dropped_by_file)
    end

    private

    def cap_by_line(file, file_muts, dropped)
      file_muts.group_by(&:line).flat_map do |_, line_muts|
        kept, over = pick(line_muts, @max_per_line)
        dropped[file]["max_per_line"] += over
        kept
      end
    end

    def cap_by_file(file, file_muts, dropped)
      kept, over = pick(file_muts, @max_per_file)
      dropped[file]["max_per_file"] += over
      kept
    end

    def cap_total(per_file, dropped)
      ring = per_file.keys
                     .sort_by { |file| Digest::SHA256.digest(JSON.generate([@seed, file])) }
                     .each_with_index.to_h
      ordered = per_file.flat_map do |file, file_muts|
        file_rank = ring.fetch(file)
        file_muts.sort_by { |m| [seen_at(m), rank(m)] }
                 .chunk { |m| seen_at(m) }
                 .flat_map do |seen, tier_muts|
                   tier_muts.each_with_index.map { |m, idx| [[seen, idx, file_rank], file, m] }
                 end
      end.sort_by(&:first)
      ordered.drop(@max_mutants).each { |_, file, _| dropped[file]["max_mutants"] += 1 }
      ordered.first(@max_mutants).map(&:last)
    end

    def pick(group, limit)
      kept = group.sort_by { |m| [seen_at(m), rank(m)] }.first(limit)
      [kept, group.size - kept.size]
    end

    def seen_at(mutation)
      @last_seen.fetch(mutation, 0.0)
    end

    def rank(mutation)
      fp = @fingerprints.fetch(mutation)
      Digest::SHA256.digest(
        JSON.generate([@seed, fp.file, fp.subject, mutation.line, mutation.edit.operator,
                       fp.description, fp.original_snippet, mutation.edit.replacement, fp.ordinal])
      )
    end
  end
end
