# frozen_string_literal: true

require_relative "../test_helper"

class LimitsTest < Minitest::Test
  LIMITS = Jobcompat::Limits
  KIB = 1_024
  MIB = KIB * KIB

  def test_default_limits_are_pinned
    assert_equal 10_000, LIMITS::TREE_RECORDS
    assert_equal 8 * MIB, LIMITS::TREE_METADATA_BYTES
    assert_equal 4 * KIB, LIMITS::TREE_PATH_BYTES
    assert_equal 4 * KIB + 256, LIMITS::TREE_FRAME_BYTES
    assert_equal MIB, LIMITS::BLOB_BYTES
    assert_equal MIB, LIMITS::POLICY_BLOB_BYTES
    assert_equal 256, LIMITS::BATCH_HEADER_BYTES
    assert_equal 16 * KIB, LIMITS::SHORT_STDOUT_BYTES
    assert_equal 16 * KIB, LIMITS::STDERR_RETAINED_BYTES
    assert_equal MIB, LIMITS::STDERR_TOTAL_BYTES
    assert_equal 30, LIMITS::GIT_IO_SECONDS
    assert_equal 32 * MIB, LIMITS::SELECTED_SOURCE_BYTES
    assert_equal 128 * MIB, LIMITS::PAIR_SOURCE_BYTES
    assert_equal 32 * MIB, LIMITS::READ_BLOBS_BYTES
    assert_equal 64 * MIB, LIMITS::PRESENCE_BUDGET_BYTES
    assert_equal 128 * MIB, LIMITS::PRESENCE_PAIR_BYTES
    assert_equal MIB * KIB, LIMITS::SEARCH_BYTES
    assert_equal 128, LIMITS::AST_DEPTH
    assert_equal 250_000, LIMITS::WALK_VISITS
    assert_equal 5_000_000, LIMITS::WORK_UNITS
    assert_equal 8 * MIB, LIMITS::LEX_BYTES_FILE
    assert_equal 64 * MIB, LIMITS::LEX_BYTES_PAIR
    assert_equal 32_000, LIMITS::FACTS_REVISION
    assert_equal 50_000, LIMITS::FACTS_PAIR
    assert_equal 16 * MIB, LIMITS::DERIVED_REVISION
    assert_equal 32 * MIB, LIMITS::DERIVED_PAIR
    assert_equal 1_000, LIMITS::SYNTAX_DIAGNOSTICS
    assert_equal MIB, LIMITS::CONFIG_BYTES
    assert_equal 16_384, LIMITS::YAML_EVENTS
    assert_equal 32, LIMITS::YAML_DEPTH
    assert_equal 128, LIMITS::GLOBS_TOTAL
    assert_equal KIB, LIMITS::GLOB_BYTES
    assert_equal 1_024, LIMITS::IGNORE_ENTRIES
    assert_equal 5_000, LIMITS::ALIAS_IDENTITIES_REVISION
    assert_equal 10_000, LIMITS::ALIAS_IDENTITIES_PAIR
    assert_equal 64, LIMITS::ALIAS_CHAIN_ELEMENTS
    assert_equal 100_000, LIMITS::ALIAS_CHAIN_TOTAL
    assert_equal 250_000, LIMITS::ALIAS_WORK_UNITS
    assert_equal 250_000, LIMITS::OUTPUT_ENTRIES
    assert_equal 16 * MIB, LIMITS::OUTPUT_BYTES
  end

  def test_charge_is_inclusive_and_stops_before_the_exceeding_unit
    budget = Jobcompat::Budget.new(work: 5)
    budget.charge(:work, 4)
    budget.charge(:work)
    assert_equal 5, budget.count(:work)
    assert_equal 0, budget.remaining(:work)

    error = assert_raises(Jobcompat::Error) { budget.charge(:work) }
    assert_equal "resource_limit", error.category
    assert_equal "Analysis exceeds the work limit of 5 units.", error.message
    assert_equal 5, budget.count(:work)
  end

  def test_admit_compares_a_size_without_consuming
    budget = Jobcompat::Budget.new(blob_bytes: 16)
    budget.admit(:blob_bytes, 16)
    error = assert_raises(Jobcompat::Error) { budget.admit(:blob_bytes, 17) }
    assert_equal "resource_limit", error.category
    assert_equal "Blob exceeds the per-file limit of 16 bytes.", error.message
    assert_equal 0, budget.count(:blob_bytes)
  end

  def test_messages_report_the_effective_limit
    error = assert_raises(Jobcompat::Error) { Jobcompat::Budget.new.admit(:alias_chain_elements, 65) }
    assert_equal "Alias chain depth exceeds the limit of 64.", error.message
    error = assert_raises(Jobcompat::Error) { Jobcompat::Budget.new(output_bytes: 40).charge(:output_bytes, 41) }
    assert_equal "Report exceeds the output size limit of 40 bytes.", error.message
  end

  def test_reset_revision_only_clears_revision_scoped_counters
    budget = Jobcompat::Budget.new
    budget.charge(:work)
    budget.charge(:facts_revision)
    budget.charge(:facts_pair)
    budget.charge(:walk_visits)
    budget.charge(:lex_bytes_file)
    budget.charge(:derived_revision)
    budget.reset_revision
    assert_equal 0, budget.count(:facts_revision)
    assert_equal 0, budget.count(:walk_visits)
    assert_equal 0, budget.count(:lex_bytes_file)
    assert_equal 0, budget.count(:derived_revision)
    assert_equal 1, budget.count(:work)
    assert_equal 1, budget.count(:facts_pair)
  end

  def test_reset_file_only_clears_per_file_counters
    budget = Jobcompat::Budget.new
    budget.charge(:walk_visits)
    budget.charge(:lex_bytes_file)
    budget.charge(:facts_revision)
    budget.reset_file
    assert_equal 0, budget.count(:walk_visits)
    assert_equal 0, budget.count(:lex_bytes_file)
    assert_equal 1, budget.count(:facts_revision)
  end

  def test_fact_and_retain_charge_revision_and_pair
    budget = Jobcompat::Budget.new
    budget.fact
    assert_equal 1, budget.count(:facts_revision)
    assert_equal 1, budget.count(:facts_pair)
    budget.fact(2)
    assert_equal 3, budget.count(:facts_revision)

    budget.retain(2, "abcd", ["ab", 5])
    assert_equal 30, budget.count(:derived_revision)
    assert_equal 30, budget.count(:derived_pair)
  end

  def test_pair_only_retained_data_never_consumes_a_revision_ledger
    budget = Jobcompat::Budget.new
    budget.retain_pair(1, "ab")
    assert_equal 0, budget.count(:derived_revision)
    assert_equal 10, budget.count(:derived_pair)
    budget.reserve(10)
    assert_equal 10, budget.count(:derived_revision)
    assert_equal 20, budget.count(:derived_pair)
  end

  def test_open_revision_switches_between_independent_windows
    budget = Jobcompat::Budget.new
    budget.open_revision("base")
    budget.fact
    budget.open_revision("head")
    budget.fact
    budget.fact
    assert_equal 2, budget.count(:facts_revision)
    budget.open_revision("base")
    assert_equal 1, budget.count(:facts_revision)
    assert_equal 3, budget.count(:facts_pair)
  end

  def test_copy_admits_a_logical_copy_of_an_admitted_structure
    budget = Jobcompat::Budget.new
    budget.copy("ab" => ["cd", 5])
    assert_equal 28, budget.count(:derived_revision)
    assert_equal 28, budget.count(:derived_pair)
    budget.reserve_pair(10)
    assert_equal 28, budget.count(:derived_revision)
    assert_equal 38, budget.count(:derived_pair)
  end

  def test_inspect_bytes_is_an_upper_bound_on_escaped_inspect_output
    samples = [
      "",
      "plain",
      "\x00\x01\x1f" * 16,
      '"\\#$' * 8,
      "café 日本語 \u202E \u{100000}",
      :IDENTIFIER,
      :"weird\x01sym",
      [[:IDENTIFIER, "\x01" * 20], true, false, nil, 12_345],
      {"key\n1" => [:SYM, "val\x00"]}
    ]
    samples.each do |sample|
      bound = Jobcompat::Budget.inspect_bytes(sample)
      assert_operator bound, :>=, sample.inspect.bytesize, "underestimated inspect size for #{sample.inspect}"
    end
    budget = Jobcompat::Budget.new
    budget.reserve_inspect("\x01" * 10, work: :work)
    assert_equal 62, budget.count(:derived_revision)
    assert_equal 62, budget.count(:derived_pair)
  end

  def test_reserve_inspect_admits_two_visits_per_element_to_the_named_counter
    value = ["a", {"key" => [:b, nil]}, []]
    nodes = 1 + 3 + 2 + 2
    counted = Jobcompat::Budget.new(alias_work: 2 * nodes)
    counted.reserve_inspect(value, work: :alias_work)
    assert_equal [2 * nodes, 0], [counted.count(:alias_work), counted.count(:work)]
    assert_equal Jobcompat::Budget.inspect_bytes(value), counted.count(:derived_pair)
    # No structure can be measured without naming the ledger that pays for it.
    assert_raises(ArgumentError) { Jobcompat::Budget.new.reserve_inspect(value) }
    assert_raises(Jobcompat::Error) { Jobcompat::Budget.new(alias_work: 2 * nodes - 1).reserve_inspect(value, work: :alias_work) }
  end

  def test_invalid_overrides_are_rejected
    assert_raises(ArgumentError) { Jobcompat::Budget.new(unknown_counter: 1) }
    assert_raises(ArgumentError) { Jobcompat::Budget.new(work: -1) }
    assert_raises(ArgumentError) { Jobcompat::Budget.new(work: "many") }
  end

  def test_float_units_support_time_limits
    budget = Jobcompat::Budget.new(git_io_seconds: 1)
    budget.charge(:git_io_seconds, 0.5)
    budget.charge(:git_io_seconds, 0.5)
    error = assert_raises(Jobcompat::Error) { budget.charge(:git_io_seconds, 0.001) }
    assert_equal "Git I/O exceeds the time limit of 1 seconds.", error.message
  end

  def test_error_factories_select_the_category
    assert_equal "resource_limit", Jobcompat::Error.resource_limit("x").category
    assert_equal "git_error", Jobcompat::Error.git("x").category
    assert_equal "config_error", Jobcompat::Error.config("x").category
    assert_equal "internal_error", Jobcompat::Error.internal("x").category
  end
end
