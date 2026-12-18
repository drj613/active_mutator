require "etc"

module ActiveMutator
  Config = Data.define(:paths, :since, :since_exact, :subject_filter, :jobs, :format, :requires,
                       :timeout_factor, :timeout_floor, :force_baseline, :root,
                       :preload_helper, :serial_patterns, :spec_paths,
                       :browser_boot_seconds,
                       :accept_survivors, :exclude, :max_mutants, :max_per_file, :max_per_line, :seed, :debug_plan,
                       :fail_at, :fail_at_covered, :adaptive_timeout, :operators,
                       :class_level, :class_level_closure_cap, :allow_empty,
                       :diagnostics, :events_file, :sample_interval, :max_rss, :audit_tests,
                       :fail_on_no_kills, :incremental, :markdown_per_file, :skip, :ignore) do
    # Defaults for the fields added since 0.7.0, so a Config built by hand
    # (specs, embedding hosts) doesn't have to name them. `max_rss` is in kB.
    def initialize(since_exact: false, max_per_file: nil, max_per_line: nil, seed: 0,
                   fail_at_covered: nil, diagnostics: false, events_file: nil,
                   sample_interval: 5.0, max_rss: nil, audit_tests: false, fail_on_no_kills: false,
                   incremental: false, markdown_per_file: 7, skip: [],
                   ignore: { operators: [], subjects: [] }, **fields)
      super
    end
  end
end
