module Jobcompat
  # Fixed resource limits for one analysis invocation (spec-v0.3.2 §5).
  # Limits are inclusive: a budget stops right before the unit that would
  # exceed its limit. No public configuration can raise them.
  module Limits
    KIB = 1_024
    MIB = KIB * KIB
    GIB = MIB * KIB

    # GitRepository/tree
    TREE_RECORDS = 10_000
    TREE_METADATA_BYTES = 8 * MIB
    TREE_PATH_BYTES = 4 * KIB
    TREE_FRAME_BYTES = 4 * KIB + 256

    # GitRepository/object
    BLOB_BYTES = 1 * MIB
    POLICY_BLOB_BYTES = 1 * MIB
    BATCH_HEADER_BYTES = 256

    # GitRepository/transport
    SHORT_STDOUT_BYTES = 16 * KIB
    STDERR_RETAINED_BYTES = 16 * KIB
    STDERR_TOTAL_BYTES = 1 * MIB
    GIT_IO_SECONDS = 30

    # SnapshotBuilder/source
    SELECTED_SOURCE_BYTES = 32 * MIB
    PAIR_SOURCE_BYTES = 128 * MIB
    READ_BLOBS_BYTES = 32 * MIB

    # RevisionSnapshot/presence
    PRESENCE_BUDGET_BYTES = 64 * MIB
    PRESENCE_PAIR_BYTES = 128 * MIB
    SEARCH_BYTES = 1 * GIB

    # Analyzer/parser and derived work
    AST_DEPTH = 128
    WALK_VISITS = 250_000
    WORK_UNITS = 5_000_000
    LEX_BYTES_FILE = 8 * MIB
    LEX_BYTES_PAIR = 64 * MIB

    # Retained facts and derived data
    FACTS_REVISION = 32_000
    FACTS_PAIR = 50_000
    DERIVED_REVISION = 16 * MIB
    DERIVED_PAIR = 32 * MIB

    # Diagnostics and configuration
    SYNTAX_DIAGNOSTICS = 1_000
    CONFIG_BYTES = 1 * MIB
    YAML_EVENTS = 16_384
    YAML_DEPTH = 32
    GLOBS_TOTAL = 128
    GLOB_BYTES = 1 * KIB
    IGNORE_ENTRIES = 1_024

    # AliasResolver/Engine
    ALIAS_IDENTITIES_REVISION = 5_000
    ALIAS_IDENTITIES_PAIR = 10_000
    ALIAS_CHAIN_ELEMENTS = 64
    ALIAS_CHAIN_TOTAL = 100_000
    ALIAS_WORK_UNITS = 250_000

    # Engine/Formatter
    OUTPUT_ENTRIES = 250_000
    OUTPUT_BYTES = 16 * MIB
  end

  # Pair-wide ledger of consumed work for one invocation. The CLI owns the
  # budget for the whole base/head pair and passes it to every component.
  # Exceeding a limit raises a +resource_limit+ error before the exceeding
  # unit is consumed.
  class Budget
    # name => [default limit, fixed message template]. Messages contain
    # numbers only; they never contain paths, input, or exception text.
    DEFINITIONS = {
      tree_records: [Limits::TREE_RECORDS, "Git tree exceeds the record limit of %d."],
      tree_bytes: [Limits::TREE_METADATA_BYTES, "Git tree metadata exceeds the limit of %d bytes."],
      tree_path: [Limits::TREE_PATH_BYTES, "Git tree entry path exceeds the limit of %d bytes."],
      tree_frame: [Limits::TREE_FRAME_BYTES, "Git tree frame exceeds the limit of %d bytes."],
      blob_bytes: [Limits::BLOB_BYTES, "Blob exceeds the per-file limit of %d bytes."],
      policy_blob_bytes: [Limits::POLICY_BLOB_BYTES, "Configuration blob exceeds the per-file limit of %d bytes."],
      short_stdout: [Limits::SHORT_STDOUT_BYTES, "Git response exceeds the limit of %d bytes."],
      stderr_total: [Limits::STDERR_TOTAL_BYTES, "Git stderr exceeds the total limit of %d bytes."],
      git_io_seconds: [Limits::GIT_IO_SECONDS, "Git I/O exceeds the time limit of %g seconds."],
      selected_bytes: [Limits::SELECTED_SOURCE_BYTES, "Selected source exceeds the per-revision limit of %d bytes."],
      source_bytes: [Limits::PAIR_SOURCE_BYTES, "Analysis exceeds the pair source limit of %d bytes."],
      collection_bytes: [Limits::READ_BLOBS_BYTES, "Requested blobs exceed the collection limit of %d bytes."],
      presence_bytes: [Limits::PRESENCE_PAIR_BYTES, "Presence verification exceeds the source limit of %d bytes."],
      search_bytes: [Limits::SEARCH_BYTES, "Presence verification exceeds the search limit of %d bytes."],
      ast_depth: [Limits::AST_DEPTH, "Source nesting exceeds the depth limit of %d."],
      walk_visits: [Limits::WALK_VISITS, "Analysis exceeds the per-file visit limit of %d."],
      work: [Limits::WORK_UNITS, "Analysis exceeds the work limit of %d units."],
      lex_bytes_file: [Limits::LEX_BYTES_FILE, "Lexing exceeds the per-file limit of %d bytes."],
      lex_bytes: [Limits::LEX_BYTES_PAIR, "Lexing exceeds the pair limit of %d bytes."],
      facts_revision: [Limits::FACTS_REVISION, "Analysis exceeds the per-revision fact limit of %d."],
      facts_pair: [Limits::FACTS_PAIR, "Analysis exceeds the pair fact limit of %d."],
      derived_revision: [Limits::DERIVED_REVISION, "Analysis exceeds the per-revision retained-data limit of %d bytes."],
      derived_pair: [Limits::DERIVED_PAIR, "Analysis exceeds the pair retained-data limit of %d bytes."],
      syntax_diagnostics: [Limits::SYNTAX_DIAGNOSTICS, "Syntax diagnostics exceed the limit of %d."],
      config_bytes: [Limits::CONFIG_BYTES, "Configuration exceeds the size limit of %d bytes."],
      yaml_events: [Limits::YAML_EVENTS, "Configuration exceeds the YAML event limit of %d."],
      yaml_depth: [Limits::YAML_DEPTH, "Configuration exceeds the YAML nesting limit of %d."],
      globs_total: [Limits::GLOBS_TOTAL, "Configuration exceeds the scan glob limit of %d."],
      glob_bytes: [Limits::GLOB_BYTES, "Configuration exceeds the scan glob length limit of %d bytes."],
      ignore_entries: [Limits::IGNORE_ENTRIES, "Configuration exceeds the ignore entry limit of %d."],
      alias_identities_revision: [Limits::ALIAS_IDENTITIES_REVISION, "Alias graph exceeds the per-revision identity limit of %d."],
      alias_identities_pair: [Limits::ALIAS_IDENTITIES_PAIR, "Alias graph exceeds the pair identity limit of %d."],
      alias_chain_elements: [Limits::ALIAS_CHAIN_ELEMENTS, "Alias chain depth exceeds the limit of %d."],
      alias_chain_total: [Limits::ALIAS_CHAIN_TOTAL, "Alias chains exceed the per-snapshot limit of %d elements."],
      alias_work: [Limits::ALIAS_WORK_UNITS, "Alias resolution exceeds the work limit of %d units."],
      output_entries: [Limits::OUTPUT_ENTRIES, "Report exceeds the output entry limit of %d."],
      output_bytes: [Limits::OUTPUT_BYTES, "Report exceeds the output size limit of %d bytes."]
    }.freeze

    # Counters that belong to one revision and restart for the next one.
    REVISION_SCOPED = %i[
      tree_records
      tree_bytes
      selected_bytes
      walk_visits
      lex_bytes_file
      facts_revision
      derived_revision
      alias_identities_revision
    ].freeze

    attr_reader :limits

    # Overrides exist for tests that exercise limit-1/limit/limit+1
    # behaviour with small fixtures. The CLI always uses the defaults.
    def initialize(**overrides)
      @limits = DEFINITIONS.to_h { |name, (limit, _template)| [name, limit] }
      overrides.each do |name, limit|
        raise ArgumentError, "unknown budget: #{name.inspect}" unless DEFINITIONS.key?(name)
        raise ArgumentError, "invalid limit: #{name.inspect}" unless limit.is_a?(Numeric) && limit >= 0
        @limits[name] = limit
      end
      @counts = Hash.new(0)
      @windows = {}
      @current = nil
    end

    def limit(name)
      @limits.fetch(name)
    end

    def count(name)
      @counts[name]
    end

    def remaining(name)
      used = @counts[name]
      left = @limits.fetch(name) - used
      left.positive? ? left : 0
    end

    # Consumes +units+ of +name+. Raises resource_limit when the units would
    # exceed the inclusive limit; the exceeding units are not consumed.
    def charge(name, units = 1)
      return if units <= 0

      if @counts[name] + units > @limits.fetch(name)
        raise Error.new(message(name), category: "resource_limit")
      end
      @counts[name] += units
    end

    # Checks one indivisible item (a byte size, depth, or count) against a
    # per-item limit without consuming anything.
    def admit(name, size)
      raise Error.new(message(name), category: "resource_limit") if size > @limits.fetch(name)
    end

    # Raises the resource_limit error for a condition detected by a caller.
    def exceeded(name)
      raise Error.new(message(name), category: "resource_limit")
    end

    # Restarts every per-revision counter. Pair-wide counters keep their
    # values, so a limit cannot be bypassed by processing many revisions.
    def fact(units = 1)
      charge(:facts_revision, units)
      charge(:facts_pair, units)
    end

    # Pair-wide derived facts (such as lazy alias-derived contracts during
    # pair comparison) consume the pair fact ledger without mutating one
    # revision's closed window.
    def fact_pair(units = 1)
      charge(:facts_pair, units)
    end

    def retain(slots, *strings)
      reserve(derived_bytes(slots, strings))
    end

    # Charges derived data before the strings or records it accounts for
    # exist. The per-revision and the pair ledger both admit it.
    def reserve(bytes)
      charge(:derived_revision, bytes)
      charge(:derived_pair, bytes)
    end

    # Pair-wide derived data: the comparison's findings, contracts and
    # output never consume the ledger of one revision.
    def retain_pair(slots, *strings)
      charge(:derived_pair, derived_bytes(slots, strings))
    end

    # Pair-wide derived data admitted before the records or strings it
    # accounts for exist.
    def reserve_pair(bytes)
      charge(:derived_pair, bytes)
    end

    # Admits a logical copy of an already admitted structure before the copy
    # is made. Strings count their bytes, every other object one slot.
    def copy(value)
      reserve(retained_bytes(value))
    end

    # Admits a safe upper bound on the byte length `value.inspect` allocates
    # (including quotes, escapes, symbol names, and separators) before `inspect`
    # is called. The `work` counter admits two visits per element, one to
    # measure it here and one to render it in `inspect`, before the element is
    # first read.
    def reserve_inspect(value, work:)
      charge(work, 2)
      reserve(self.class.inspect_bytes(value) { |children| charge(work, 2 * children) })
    end

    # Yields the number of children of each nested collection before reading them.
    def self.inspect_bytes(value, &admit)
      case value
      when String then 2 + value.bytesize * 6
      when Symbol then 3 + value.name.bytesize * 6
      when Array
        admit&.call(value.length)
        2 + value.sum { |item| inspect_bytes(item, &admit) } + (value.length > 1 ? 2 * (value.length - 1) : 0)
      when Hash
        admit&.call(2 * value.length)
        2 + value.sum { |key, item| inspect_bytes(key, &admit) + 4 + inspect_bytes(item, &admit) } + (value.length > 1 ? 2 * (value.length - 1) : 0)
      when Integer then value.to_s.bytesize
      when nil then 3
      when true then 4
      when false then 5
      else 64
      end
    end

    def reset_file
      @counts[:lex_bytes_file] = 0
      @counts[:walk_visits] = 0
    end

    # Forgets every per-revision window and zeroes its counters.
    def reset_revision
      @windows = {}
      @current = nil
      REVISION_SCOPED.each { |name| @counts[name] = 0 }
      self
    end

    # Switches to the per-revision ledger of `label`. Base and head keep
    # separate per-revision counters, each continuing where its own build
    # or presence check left off; pair-wide counters are never touched.
    def open_revision(label)
      @windows[@current] = REVISION_SCOPED.to_h { |name| [name, @counts[name]] } if @current
      @current = label
      saved = @windows[label]
      REVISION_SCOPED.each { |name| @counts[name] = saved ? saved[name] : 0 }
      self
    end

    # Tree records and metadata are admitted per tree read (one revision).
    def reset_tree
      @counts[:tree_records] = 0
      @counts[:tree_bytes] = 0
      self
    end

    private

    # Bytes a logical copy of `value` retains: its text, and eight bytes per
    # array, hash or other element slot.
    def retained_bytes(value)
      case value
      when String then value.bytesize
      when Array then 8 + value.sum { |item| retained_bytes(item) }
      when Hash then 8 + value.sum { |key, item| retained_bytes(key) + retained_bytes(item) }
      else 8
      end
    end

    def derived_bytes(slots, strings)
      slots * 8 + strings.sum { |value| value.is_a?(String) ? value.bytesize : (value.is_a?(Array) ? value.sum { |item| item.is_a?(String) ? item.bytesize : 8 } : 8) }
    end

    def message(name)
      limit, template = DEFINITIONS.fetch(name)
      format(template, @limits.fetch(name, limit))
    end
  end
end
