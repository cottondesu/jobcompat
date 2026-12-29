# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/source_snapshot"
require_relative "../support/legacy_alias_resolver"

class AliasBudgetTest < Minitest::Test
  include SourceSnapshot
  def resolve(source, label: "head", budget: Jobcompat::Budget.new)
    repository = SourceRepository.new(sources: { "app/job.rb" => source })
    Jobcompat::SnapshotBuilder.new(repository, Jobcompat::Config.defaults, budget: budget).build(label, label, label)
  end

  def edges(prefix, count)
    (0...count).map { |index| "#{prefix}#{index} = #{index == count - 1 ? "NewJob" : "#{prefix}#{index + 1}"}\n" }.join
  end

  def chain(prefix, count)
    direct_job + edges(prefix, count)
  end

  def limit_error(**limits)
    error = assert_raises(Jobcompat::Error) { resolve(chain("Alias", 4), budget: Jobcompat::Budget.new(**limits)) }
    assert_equal "resource_limit", error.category
    error.message
  end

  def test_chain_depth_limit_is_inclusive_and_exceeded_chains_are_not_resolved
    within = resolve(chain("Alias", 3), budget: Jobcompat::Budget.new(alias_chain_elements: 4)).aliases.fetch("Alias0")
    assert within.resolved?
    assert_equal %w[Alias0 Alias1 Alias2 NewJob], within.chain
    assert_equal "Alias chain depth exceeds the limit of 4.", limit_error(alias_chain_elements: 4)
  end

  def test_total_chain_elements_are_capped_per_snapshot
    ten = direct_job + edges("Left", 2) + edges("Right", 2)
    resolved = resolve(ten, budget: Jobcompat::Budget.new(alias_chain_total: 10)).aliases
    assert_equal 10, resolved.values.sum { |resolution| resolution.chain.length }
    eleven = direct_job + edges("Left", 3) + edges("Right", 1)
    error = assert_raises(Jobcompat::Error) { resolve(eleven, budget: Jobcompat::Budget.new(alias_chain_total: 10)) }
    assert_equal "Alias chains exceed the per-snapshot limit of 10 elements.", error.message
  end

  def test_alias_identity_counts_are_capped_per_revision_and_per_pair
    three = direct_job + edges("Id", 1) + edges("Jd", 1) + edges("Kd", 1)
    resolve(three, budget: Jobcompat::Budget.new(alias_identities_revision: 3))
    error = assert_raises(Jobcompat::Error) { resolve(three, budget: Jobcompat::Budget.new(alias_identities_revision: 2)) }
    assert_equal "Alias graph exceeds the per-revision identity limit of 2.", error.message

    budget = Jobcompat::Budget.new(alias_identities_pair: 3)
    resolve(direct_job + edges("Id", 1) + edges("Jd", 1), label: "base", budget: budget)
    resolve(direct_job + edges("Kd", 1), label: "head", budget: budget)
    error = assert_raises(Jobcompat::Error) { resolve(direct_job + edges("Ld", 1), label: "third", budget: budget) }
    assert_equal "Alias graph exceeds the pair identity limit of 3.", error.message

    # Incremental pre-insertion accounting: `seen_names` never admits a new identity
    # before revision/pair identity limits and derived slot retention approve it.
    loc = Jobcompat::Location.new("head", "app/job.rb", 1, 1, "worker_declaration", nil)
    candidates = %w[Alpha0 Alpha0 Beta1 Gamma2].map do |id|
      Jobcompat::AliasCandidate.new(id, "NewJob", false, [], true, loc, [[id]])
    end
    seen_inserts = 0
    hook = Module.new do
      define_method(:[]=) do |key, value|
        if Thread.current[:test_track_alias_seen] && key.is_a?(String) && %w[Alpha0 Beta1 Gamma2].include?(key) && value == true
          seen_inserts += 1
        end
        super(key, value)
      end
    end
    Hash.prepend(hook)

    [{alias_identities_revision: 0}, {alias_identities_pair: 0}, {derived_revision: 0}].each do |zero_cap|
      seen_inserts = 0
      Thread.current[:test_track_alias_seen] = true
      begin
        err = assert_raises(Jobcompat::Error) do
          Jobcompat::AliasResolver.new({}, [], candidates, [], budget: Jobcompat::Budget.new(**zero_cap))
        end
        assert_equal "resource_limit", err.category
        assert_equal 0, seen_inserts
      ensure
        Thread.current[:test_track_alias_seen] = false
      end
    end

    # Duplicate candidates for Alpha0 charge once; limit 2 admits Alpha0 and Beta1 (2 inserts),
    # then rejects Gamma2 BEFORE inserting Gamma2 into `seen_names`.
    seen_inserts = 0
    Thread.current[:test_track_alias_seen] = true
    begin
      err = assert_raises(Jobcompat::Error) do
        Jobcompat::AliasResolver.new({}, [], candidates, [], budget: Jobcompat::Budget.new(alias_identities_revision: 2))
      end
      assert_equal "resource_limit", err.category
      assert_equal 2, seen_inserts
    ensure
      Thread.current[:test_track_alias_seen] = false
    end
    Jobcompat::AliasResolver.new({}, [], candidates, [], budget: Jobcompat::Budget.new(alias_identities_revision: 3, alias_identities_pair: 3))
  end

  def test_resolution_work_is_capped
    error = assert_raises(Jobcompat::Error) { resolve(chain("Alias", 2), budget: Jobcompat::Budget.new(alias_work: 3)) }
    assert_equal "Alias resolution exceeds the work limit of 3 units.", error.message
  end

  def test_resolver_admits_its_grouped_indexes_before_resolution_work
    candidate = Jobcompat::AliasCandidate.new("Alias0", "NewJob", false, nil, true,
                                              Jobcompat::Location.new("head", "app/job.rb", 1, 1, "worker_declaration", nil), [[]])
    budget = Jobcompat::Budget.new(derived_revision: 0)
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::AliasResolver.new({"NewJob" => nil}, [], [candidate], [], budget: budget)
    end
    assert_equal "resource_limit", error.category
    assert_equal 0, budget.count(:alias_work)
  end

  def test_derived_consumer_contract_is_admitted_before_it_is_built
    snapshot = resolve(chain("Alias", 1) + "UnresolvedAlias = MissingTarget\n")
    assert_equal "Alias0", snapshot.consumer("Alias0").name

    with_calls = 0
    hook = Module.new do
      define_method(:with) do |**kwargs|
        with_calls += 1 if Thread.current[:test_track_contract_with]
        super(**kwargs)
      end
    end
    Jobcompat::Contract.prepend(hook)

    # 1. C1-V2 counterexample: facts_pair: 0 must reject before building derived Contract (`terminal.with`).
    with_calls = 0
    Thread.current[:test_track_contract_with] = true
    begin
      zero_budget = Jobcompat::Budget.new(facts_pair: 0)
      error = assert_raises(Jobcompat::Error) { snapshot.consumer("Alias0", budget: zero_budget) }
      assert_equal "resource_limit", error.category
      assert_equal "Analysis exceeds the pair fact limit of 0.", error.message
      assert_equal 0, zero_budget.count(:facts_pair)
      assert_equal 0, with_calls

      # Direct worker lookup and unresolved alias lookup charge 0 extra facts even at facts_pair: 0.
      assert_equal "NewJob", snapshot.consumer("NewJob", budget: zero_budget).name
      assert_nil snapshot.consumer("UnresolvedAlias", budget: zero_budget)
      assert_equal 0, zero_budget.count(:facts_pair)
      assert_equal 0, with_calls
    ensure
      Thread.current[:test_track_contract_with] = false
    end

    # 2. Exact boundary: facts_pair: 1 and exact derived_pair pass; derived_pair - 1 fails without calling `with`.
    measure = Jobcompat::Budget.new
    snapshot.consumer("Alias0", budget: measure)
    assert_equal 1, measure.count(:facts_pair)
    charged = measure.count(:derived_pair)
    assert_operator charged, :>, 0
    assert_operator charged, :<, 512
    snapshot.consumer("Alias0", budget: Jobcompat::Budget.new(facts_pair: 1, derived_pair: charged))

    with_calls = 0
    Thread.current[:test_track_contract_with] = true
    begin
      error = assert_raises(Jobcompat::Error) { snapshot.consumer("Alias0", budget: Jobcompat::Budget.new(derived_pair: charged - 1)) }
      assert_equal "resource_limit", error.category
      assert_equal 0, with_calls
    ensure
      Thread.current[:test_track_contract_with] = false
    end

    # 3. Engine caches per (label, name): 1 pair fact per distinct resolved alias revision, 0 on cache hits,
    #    and revision-scoped ledgers (:facts_revision, :derived_revision) remain untouched during Engine comparison.
    full_budget = Jobcompat::Budget.new
    base_snap = resolve(direct_job("NewJob", "a") + "Alias0 = NewJob\n", label: "base", budget: full_budget)
    head_snap = resolve(direct_job("NewJob", "a, b") + "Alias0 = NewJob\n", label: "head", budget: full_budget)
    rev_before = [full_budget.count(:facts_revision), full_budget.count(:derived_revision)]
    pair_facts_before = full_budget.count(:facts_pair)
    engine = Jobcompat::Engine.new(base_snap, head_snap, budget: full_budget)
    # Exactly 2 alias-derived Contracts (base Alias0 + head Alias0) during Engine initialization.
    assert_equal pair_facts_before + 2, full_budget.count(:facts_pair)
    result = engine.evaluate(with_explanations: true)
    assert_equal %w[JC006 JC006], result[:findings].map { |f| f[:rule_id] }
    assert_equal rev_before, [full_budget.count(:facts_revision), full_budget.count(:derived_revision)]
    # Consumer cache hits charge 0 extra Contract facts; the 2 emitted JC006 findings charge +2 pair facts (= +4 total).
    assert_equal pair_facts_before + 4, full_budget.count(:facts_pair)

    capped_pair = Jobcompat::Budget.new(facts_pair: pair_facts_before + 1)
    b2 = resolve(direct_job("NewJob", "a") + "Alias0 = NewJob\n", label: "base", budget: capped_pair)
    h2 = resolve(direct_job("NewJob", "a, b") + "Alias0 = NewJob\n", label: "head", budget: capped_pair)
    error = assert_raises(Jobcompat::Error) { Jobcompat::Engine.new(b2, h2, budget: capped_pair).evaluate }
    assert_equal "resource_limit", error.category
    assert_equal "Analysis exceeds the pair fact limit of #{pair_facts_before + 1}.", error.message
  end

  def test_ordered_fingerprints_admit_escaped_inspect_bytes_before_building
    loc_a = Jobcompat::Location.new("head", "app/a.rb", 1, 1, "worker_declaration", nil)
    loc_b = Jobcompat::Location.new("head", "app/b.rb", 2, 1, "worker_declaration", nil)
    # Raw byte size is 120 B, whereas Ruby `.inspect` escapes control bytes to `\u0001` (> 720 B).
    control_payload = "\x01" * 120
    binding_a = Jobcompat::ConstantBinding.new("Alias0", "write", loc_a, [control_payload, :IDENTIFIER])
    binding_b = Jobcompat::ConstantBinding.new("Alias0", "write", loc_b, ["plain", :IDENTIFIER])
    candidate = Jobcompat::AliasCandidate.new("Alias0", "NewJob", false, [], true, loc_a, [["Alias0"]])
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::AliasResolver.new({}, [binding_a, binding_b], [candidate], [], budget: Jobcompat::Budget.new(derived_revision: 400)).resolve
    end
    assert_equal "resource_limit", error.category

    measure = Jobcompat::Budget.new
    resolutions = Jobcompat::AliasResolver.new({}, [binding_a, binding_b], [candidate], [], budget: measure).resolve
    assert_equal "alias_binding_conflict", resolutions.fetch("Alias0").unknown_reason
    assert_operator measure.count(:derived_revision), :>=, binding_a.fingerprint_parts.inspect.bytesize
  end

  def test_budgeted_resolver_matches_the_v0_3_1_oracle
    srand(20_261_220)
    sources = 40.times.map do
      direct_job + 8.times.map do
        case rand(6)
        when 0, 1 then "N#{rand(8)} = N#{rand(8)}\n"
        when 2 then "N#{rand(8)} = cond ? N#{rand(8)} : N#{rand(8)}\n"
        when 3 then "V#{rand(8)} = 1\n"
        when 4 then "N#{rand(8)} = Missing#{rand(3)}\n"
        else "N#{rand(8)} = N#{rand(8)}\n" * (rand(2) + 1)
        end
      end.join
    end
    [2, 3, 10, 63].each { |count| sources << direct_job + (0...count).map { |index| "C#{index} = C#{(index + 1) % count}\n" }.join }
    sources << direct_job + "A = B\nB = C\nC = NewJob\nD = C\n"
    sources << direct_job + "A = B\nA = C\nB = NewJob\nC = Missing\n"
    sources.each do |source|
      snapshot = resolve(source)
      analyzer = Jobcompat::Analyzer.new("head", "app/job.rb", source, index: Jobcompat::DefinedConstantIndex.new).analyze
      legacy = Jobcompat::LegacyAliasResolver.new(snapshot.workers, analyzer.bindings, analyzer.alias_candidates, analyzer.ambiguous_bindings).resolve
      assert_equal legacy, snapshot.aliases
    end
  end

  def test_initial_scan_admits_work_before_iterating_and_respects_exact_boundaries
    loc_a = Jobcompat::Location.new("head", "app/a.rb", 1, 1, "worker_declaration", nil)
    loc_b = Jobcompat::Location.new("head", "app/b.rb", 2, 1, "worker_declaration", nil)
    cand_dup1 = Jobcompat::AliasCandidate.new("Alpha0", "NewJob", false, [], true, loc_a, [["Alpha0", 1]])
    cand_dup2 = Jobcompat::AliasCandidate.new("Alpha0", "NewJob", false, [], true, loc_b, [["Alpha0", 2]])
    cand_beta = Jobcompat::AliasCandidate.new("Beta1", "NewJob", false, [], true, loc_a, [["Beta1"]])
    bind_a1 = Jobcompat::ConstantBinding.new("Alpha0", "write", loc_a, ["a1"])
    bind_a2 = Jobcompat::ConstantBinding.new("Alpha0", "write", loc_b, ["a2"])
    bind_b1 = Jobcompat::ConstantBinding.new("Beta1", "write", loc_a, ["b1"])
    amb_b1 = Jobcompat::ConstantBinding.new("Beta1", "declaration", loc_b, ["amb"])

    # 1. Zero work budget never begins iterating candidates, bindings, or ambiguous_bindings.
    [[[cand_dup1, cand_dup2], [], []], [[], [bind_a1], []], [[], [], [amb_b1]]].each do |cands, binds, ambs|
      visited = 0
      [cands, binds, ambs].each do |list|
        list.define_singleton_method(:each) do |&blk|
          super() do |item|
            visited += 1
            blk.call(item)
          end
        end
        list.define_singleton_method(:group_by) do |&blk|
          visited += 1
          super(&blk)
        end
      end
      err = assert_raises(Jobcompat::Error) do
        Jobcompat::AliasResolver.new({}, binds, cands, ambs, budget: Jobcompat::Budget.new(work: 0))
      end
      assert_equal "resource_limit", err.category
      assert_equal "Analysis exceeds the work limit of 0 units.", err.message
      assert_equal 0, visited
    end

    # 2. Duplicate identities and multiple bindings:
    #    - 3 candidates (2 duplicate Alpha0, 1 Beta1), 3 bindings (2 distinct identity groups), 1 ambiguous = 7 total items.
    #    - Independent expected work = 3 (seen_names scan) + 7 (group_by scan) + 2 (grouped_bindings transform_values) = 12 units.
    #    - Identities charged = 2 (Alpha0, Beta1).
    candidates = [cand_dup1, cand_dup2, cand_beta]
    bindings = [bind_a2, bind_a1, bind_b1]
    ambiguous = [amb_b1]
    expected_work = candidates.length + (candidates.length + bindings.length + ambiguous.length) + 2
    assert_equal 12, expected_work

    measured = Jobcompat::Budget.new
    Jobcompat::AliasResolver.new({}, bindings, candidates, ambiguous, budget: measured)
    assert_equal expected_work, measured.count(:work)
    assert_equal 2, measured.count(:alias_identities_revision)
    assert_equal 2, measured.count(:alias_identities_pair)

    # Exact work boundary succeeds; exact - 1 fails with resource_limit.
    Jobcompat::AliasResolver.new({}, bindings, candidates, ambiguous, budget: Jobcompat::Budget.new(work: expected_work))
    err_minus_one = assert_raises(Jobcompat::Error) do
      Jobcompat::AliasResolver.new({}, bindings, candidates, ambiguous, budget: Jobcompat::Budget.new(work: expected_work - 1))
    end
    assert_equal "resource_limit", err_minus_one.category
  end

  def test_derived_binding_merge_locations_and_fingerprints_are_admitted_before_allocation
    left = Jobcompat::Location.new("head", "app/one.rb", 1, 1, "worker_declaration", nil)
    right = Jobcompat::Location.new("head", "app/two.rb", 1, 1, "worker_declaration", nil)
    extra = Jobcompat::Location.new("head", "app/three.rb", 1, 1, "worker_declaration", nil)
    binding = Jobcompat::ConstantBinding.new("LegacyJob", "write", left, ["one"])
    ambiguous_1 = Jobcompat::ConstantBinding.new("LegacyJob", "write", right, ["two"])
    ambiguous_2 = Jobcompat::ConstantBinding.new("LegacyJob", "declaration", extra, ["three"])
    candidate = Jobcompat::AliasCandidate.new("LegacyJob", "WorkerJob", true, [], true, left, ["one"])

    # 1. C1-V3 counterexample: `bindings + ambiguous` must have its 3 combined slots (24 B)
    #    and merge `:alias_work` (3 units) admitted BEFORE `Array#+` allocates the combined array.
    budget = Jobcompat::Budget.new
    resolver = Jobcompat::AliasResolver.new({}, [binding], [candidate], [ambiguous_1, ambiguous_2], budget: budget)
    bytes_after_init = budget.count(:derived_revision)
    normal_list = resolver.instance_variable_get(:@bindings).fetch("LegacyJob")
    before_plus = nil
    normal_list.define_singleton_method(:+) do |other|
      before_plus = {
        combined_len: length + other.length,
        bytes_delta: budget.count(:derived_revision) - bytes_after_init,
        alias_work: budget.count(:alias_work)
      }
      super(other)
    end
    res = resolver.resolve.fetch("LegacyJob")
    assert_equal "alias_binding_conflict", res.unknown_reason
    assert_equal [left, right, extra], res.locations
    refute_nil before_plus
    assert_equal 3, before_plus[:combined_len]
    # Before `bindings + ambiguous`:
    #   slots = 1 (@candidates.length) + 2 (names.to_h) + 1 (chain) + 2 (conflicts) + 3 (combined) = 9 slots = 72 B!
    #   alias_work = 1 (@candidates) + 1 (names.to_h) + 1 (hop) + 2 (conflicts) + 2 (bindings.any?) + 3 (merge) = 10 units!
    assert_equal 72, before_plus[:bytes_delta]
    assert_equal 10, before_plus[:alias_work]

    # 2. If derived_revision or alias_work cannot admit the combined array, `Array#+` is NEVER called!
    plus_called = false
    [
      {derived_revision: bytes_after_init + 72 - 1},
      {alias_work: 10 - 1}
    ].each do |tight_limit|
      plus_called = false
      tight_b = Jobcompat::Budget.new(**tight_limit)
      tight_res = Jobcompat::AliasResolver.new({}, [binding], [candidate], [ambiguous_1, ambiguous_2], budget: tight_b)
      tight_res.instance_variable_get(:@bindings).fetch("LegacyJob").define_singleton_method(:+) do |other|
        plus_called = true
        super(other)
      end
      err = assert_raises(Jobcompat::Error) { tight_res.resolve }
      assert_equal "resource_limit", err.category
      refute plus_called, "combined array must not be allocated when #{tight_limit.inspect} rejects"
    end

    # 3. Exact end-to-end `:alias_work` and `:derived_revision` boundaries on multi-binding resolution.
    exact_bytes = budget.count(:derived_revision)
    exact_alias_work = budget.count(:alias_work)
    exact_b = Jobcompat::Budget.new(derived_revision: exact_bytes, alias_work: exact_alias_work)
    exact_out = Jobcompat::AliasResolver.new({}, [binding], [candidate], [ambiguous_1, ambiguous_2], budget: exact_b).resolve
    assert_equal res, exact_out.fetch("LegacyJob")

    [{derived_revision: exact_bytes - 1}, {alias_work: exact_alias_work - 1}].each do |under_limit|
      err = assert_raises(Jobcompat::Error) do
        b = Jobcompat::Budget.new(**under_limit)
        Jobcompat::AliasResolver.new({}, [binding], [candidate], [ambiguous_1, ambiguous_2], budget: b).resolve
      end
      assert_equal "resource_limit", err.category
    end
  end

  # Structural nodes of a fingerprint, counted independently of the product code.
  def node_count(value)
    1 + (value.is_a?(Array) ? value.sum { |item| node_count(item) } : 0)
  end

  # Records every measuring (`sum`) and rendering (`inspect`) pass that enters
  # a list anywhere inside `value`.
  def watch_lists(value, log)
    return value unless value.is_a?(Array)
    value.each { |item| watch_lists(item, log) }
    value.define_singleton_method(:sum) { |*args, &block| log << [:measure, object_id]; super(*args, &block) }
    value.define_singleton_method(:inspect) { log << [:inspect, object_id]; super() }
    value
  end

  def fingerprint_items(*shapes)
    shapes.map.with_index do |parts, index|
      Jobcompat::ConstantBinding.new("AliasJob", "write", Jobcompat::Location.new("head", "app/a.rb", index + 1, 1, "alias", nil), parts)
    end
  end

  def order_fingerprints(items, **limits)
    budget = Jobcompat::Budget.new(**limits)
    [Jobcompat::AliasResolver.new({}, [], [], budget: budget).send(:ordered_fingerprints, items), budget]
  end

  def test_fingerprint_ordering_charges_every_measuring_and_rendering_visit
    deep = 40.times.reduce(["leaf"]) { |inner, _| [inner] }
    shapes = {
      empty: [], shallow: ["AlphaJob"], nested: ["AlphaJob", %w[remove unused], %w[keep id]],
      wide: ["AlphaJob", (1..200).map(&:to_s)], deep: ["AlphaJob", deep]
    }
    used = shapes.transform_values do |shape|
      items = fingerprint_items(shape, ["Other", :IDENTIFIER])
      # Two list passes per item, one measuring and one rendering visit per
      # node, and the single comparison that orders two items.
      expected = 2 * 2 + 2 * items.sum { |item| node_count(item.fingerprint_parts) } + 1
      ordered, budget = order_fingerprints(items)
      assert_equal items.map(&:fingerprint_parts).sort_by(&:inspect), ordered
      assert_equal expected, budget.count(:alias_work)
      bytes = budget.count(:derived_revision)
      assert_equal bytes, budget.count(:derived_pair)
      assert_operator bytes, :>=, 4 * 2 * 8 + items.sum { |item| item.fingerprint_parts.inspect.bytesize }

      exact, = order_fingerprints(items, alias_work: expected, derived_revision: bytes, derived_pair: bytes)
      assert_equal ordered, exact
      [{alias_work: expected - 1}, {derived_revision: bytes - 1}, {derived_pair: bytes - 1}].each do |limit|
        assert_equal "resource_limit", assert_raises(Jobcompat::Error) { order_fingerprints(items, **limit) }.category
      end
      expected
    end
    assert_equal used.values.uniq, used.values
  end

  def test_fingerprint_lists_are_not_entered_before_their_work_is_admitted
    log = []
    nested = %w[remove unused]
    items = fingerprint_items(["AlphaJob", nested, %w[keep id]], ["Other"])
    items.each { |item| watch_lists(item.fingerprint_parts, log) }
    root = items.first.fingerprint_parts
    entered = lambda do |limit|
      log.clear
      error = assert_raises(Jobcompat::Error) { order_fingerprints(items, alias_work: limit) }
      assert_equal "Alias resolution exceeds the work limit of #{limit} units.", error.message
      log.dup
    end
    # 4 units admit the list passes, 2 the first root, and 6 its three children.
    [0, 3, 4, 5, 6, 11].each { |limit| assert_empty entered.call(limit), "alias_work: #{limit}" }
    [12, 15].each { |limit| assert_equal [[:measure, root.object_id]], entered.call(limit) }
    assert_equal [[:measure, root.object_id], [:measure, nested.object_id]], entered.call(16)

    # Every list is measured once and rendered once, all measuring first.
    log.clear
    order_fingerprints(items)
    lists = 4
    assert_equal [:measure] * lists + [:inspect] * lists, log.map(&:first)

    # A key that does not fit the retained-data budget is never rendered.
    log.clear
    assert_raises(Jobcompat::Error) { order_fingerprints(items, derived_revision: 4 * 2 * 8) }
    assert_empty log.select { |pass, _| pass == :inspect }
  end

  def test_a_single_fingerprint_is_returned_without_walking_its_structure
    usage = [["AlphaJob"], ["AlphaJob", %w[remove unused], %w[keep id]], ["AlphaJob", (1..500).map(&:to_s)]].map do |parts|
      log = []
      items = fingerprint_items(watch_lists(parts, log))
      ordered, budget = order_fingerprints(items)
      assert_equal 1, ordered.length
      assert_same parts, ordered.first
      assert_empty log
      [{alias_work: 0}, {derived_revision: 0}].each do |limit|
        assert_raises(Jobcompat::Error) { order_fingerprints(items, **limit) }
      end
      [budget.count(:alias_work), budget.count(:derived_revision)]
    end
    # One result slot and one projection step, whatever the structure holds.
    assert_equal [[1, 8]], usage.uniq
  end

  def test_fingerprint_order_keeps_identity_and_duplicates
    first = ["b", ["x"]]
    same = ["b", ["x"]]
    last = ["c", []]
    head = ["a", :IDENTIFIER, nil, true]
    items = fingerprint_items(last, first, head, same)
    ordered, = order_fingerprints(items)
    assert_equal [head, first, first, last], ordered
    assert_same head, ordered.first
    assert_same last, ordered.last
    assert_equal [first, same].map(&:object_id).sort, ordered[1, 2].map(&:object_id).sort
  end

  def test_large_single_constant_tables_do_not_consume_alias_work_per_token
    source = direct_job + "TABLE = [#{(1..2_000).to_a.join(', ')}]\n"
    budget = Jobcompat::Budget.new(alias_work: 100)
    assert_equal "unsupported_alias_assignment", resolve(source, budget: budget).aliases.fetch("TABLE").unknown_reason
  end
end
