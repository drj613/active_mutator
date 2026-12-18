module ActiveMutator
  Analysis = Data.define(:mutations, :invalid_count, :skipped) do
    def initialize(skipped: [], **fields)
      super
    end
  end
end
