# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/source_snapshot"

class OutputBudgetTest < Minitest::Test
  include SourceSnapshot
  def envelope
    {
      schema_version: 3, tool: {name: "jobcompat", version: "0.3.2"}, status: "completed",
      comparison: {deployment_model: "rolling", base: {ref: "main", sha: "a" * 40}, head: {ref: "HEAD", sha: "b" * 40}},
      configuration: {path: nil},
      findings: [finding], suppressions: [], workers: [], diagnostics: [],
      summary: {errors: 1, warnings: 0, suppressed: 0, files_scanned: {base: 1, head: 1},
                workers: {base: 0, head: 1}, enqueue_calls: {base: 0, head: 1, unknown: 0}}
    }
  end

  def finding
    {
      rule_id: "JC005", title: "New worker", severity: "ERROR", worker: "ExportJob\n\"x\"", revisions: ["head"],
      directions: ["head_to_base"], unknown_reason: nil, message: "msg é\u202E", risk: "risk",
      remediation: ["step\none"], payload_arity: 1, extra: {nested: [], empty: {}, value: nil},
      locations: [Jobcompat::Location.new("head", "app/a.rb", 3, 5, "producer", nil)]
    }
  end

  def test_json_output_is_byte_identical_to_the_pretty_json_layout
    body = envelope
    expected = JsonLayout.pretty_json(Jobcompat::Formatter.primitive(body)) + "\n"
    assert_equal expected, Jobcompat::Formatter.json(body)
    assert_equal expected, Jobcompat::Formatter.json(body, budget: Jobcompat::Budget.new)
  end

  # The layout itself, written out byte for byte: two-space indentation, one
  # member per line, empty arrays and objects on one line, one terminal
  # newline. It does not depend on the installed json library.
  def test_json_output_layout_is_fixed_independently_of_the_json_library
    body = {a: [], b: {}, c: [[]], d: [{}], e: [1, "x\n"], f: {g: nil, h: true}}
    assert_equal <<~'JSON', Jobcompat::Formatter.json(body)
      {
        "a": [],
        "b": {},
        "c": [
          []
        ],
        "d": [
          {}
        ],
        "e": [
          1,
          "x\n"
        ],
        "f": {
          "g": null,
          "h": true
        }
      }
    JSON
  end

  def test_json_output_layout_is_identical_for_empty_and_failed_envelopes
    empty = envelope.merge(findings: [], summary: envelope[:summary].merge(errors: 0))
    assert_equal JsonLayout.pretty_json(Jobcompat::Formatter.primitive(empty)) + "\n", Jobcompat::Formatter.json(empty)
    failed = envelope.merge(status: "failed", findings: [], summary: nil,
                            diagnostics: [{category: "config_error", message: "boom", location: nil}])
    assert_equal JsonLayout.pretty_json(Jobcompat::Formatter.primitive(failed)) + "\n", Jobcompat::Formatter.json(failed)
  end

  def test_json_output_size_limit_is_inclusive
    body = envelope
    size = Jobcompat::Formatter.json(body).bytesize
    assert_equal size, Jobcompat::Formatter.json(body, budget: Jobcompat::Budget.new(output_bytes: size)).bytesize
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Formatter.json(body, budget: Jobcompat::Budget.new(output_bytes: size - 1))
    end
    assert_equal "resource_limit", error.category
    assert_equal "Report exceeds the output size limit of #{size - 1} bytes.", error.message
  end

  def test_escaped_and_json_sizes_are_measured_before_they_are_generated
    samples = ["plain ascii", "quote \" and \\ backslash", "line\nbreak\ttab\b\f\r", "\x00\x01\x1f", "\u202E U+202E",
               "café 日本語", ""]
    samples.each do |sample|
      assert_equal JSON.generate(sample).bytesize, Jobcompat::Formatter.json_bytes(sample), sample.inspect
      assert_equal Jobcompat::Formatter.safe_line(sample).bytesize, Jobcompat::Formatter.escaped_bytes(sample), sample.inspect
    end
    [1, 2, nil, true, false, 1.5].each { |value| assert_equal JSON.generate(value).bytesize, Jobcompat::Formatter.json_bytes(value) }
  end

  def test_escaped_scalars_are_admitted_before_they_are_built
    plain = envelope.merge(findings: [finding.merge(worker: "x" * 64)])
    escaped = envelope.merge(findings: [finding.merge(worker: "\x01" * 64)])
    plain_size = Jobcompat::Formatter.json(plain).bytesize
    escaped_size = Jobcompat::Formatter.json(escaped).bytesize
    assert_equal plain_size + 64 * 5, escaped_size
    Jobcompat::Formatter.json(escaped, budget: Jobcompat::Budget.new(output_bytes: escaped_size))
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Formatter.json(escaped, budget: Jobcompat::Budget.new(output_bytes: plain_size))
    end
    assert_equal "resource_limit", error.category
    assert_equal "Report exceeds the output size limit of #{plain_size} bytes.", error.message
  end

  def test_json_output_entry_limit_is_enforced
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Formatter.json(envelope, budget: Jobcompat::Budget.new(output_entries: 3))
    end
    assert_equal "Report exceeds the output entry limit of 3.", error.message
  end

  def test_text_output_places_the_policy_line_after_the_deployment_model
    policy = "Policy: git:#{"a" * 40}:.jobcompat.yml"
    lines = Jobcompat::Formatter.text(envelope, policy: policy).lines
    assert_equal "jobcompat #{Jobcompat::VERSION}\n", lines[0]
    assert_equal "Comparing main (aaaaaaa) -> HEAD (bbbbbbb)\n", lines[1]
    assert_equal "Deployment model: rolling\n", lines[2]
    assert_equal "#{policy}\n", lines[3]
    assert_equal "\n", lines[4]
    assert_equal "Summary: 1 error, 0 warnings, 0 suppressed\n", lines.last

    plain = Jobcompat::Formatter.text(envelope)
    assert_equal "\n", plain.lines[3]
    refute_includes plain, "Policy:"
    assert_equal "Summary: 1 error, 0 warnings, 0 suppressed\n", plain.lines.last
  end

  def test_text_failure_lines_and_escaping_are_unchanged
    failed = envelope.merge(status: "failed", findings: [], summary: nil,
                            diagnostics: [{category: "config_error", message: "boom\nnext", location: nil}])
    assert_equal "config_error: boom\\x0Anext\n", Jobcompat::Formatter.text(failed)
    assert_equal "\n", Jobcompat::Formatter.text(failed.merge(diagnostics: []))
    assert_equal "a\\x1Bb\\x0A", Jobcompat::Formatter.safe_line("a\eb\n")
  end

  def test_text_output_limit_is_enforced_before_writing
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Formatter.text(envelope, budget: Jobcompat::Budget.new(output_bytes: 10))
    end
    assert_equal "Report exceeds the output size limit of 10 bytes.", error.message
    size = Jobcompat::Formatter.text(envelope).bytesize
    assert_equal size, Jobcompat::Formatter.text(envelope, budget: Jobcompat::Budget.new(output_bytes: size)).bytesize
  end

  def test_jc006_explanation_charges_actual_bytes_and_slots_within_4096_budget
    base = source_snapshot(direct_job("ExampleJob", "id = nil"), "base")
    head = source_snapshot(direct_job("ExampleJob", "id"), "head")

    plain_budget = Jobcompat::Budget.new
    plain_result = Jobcompat::Engine.new(base, head, budget: plain_budget).evaluate(with_explanations: false)
    assert_equal ["JC006"], plain_result[:findings].map { |item| item[:rule_id] }

    explain_budget = Jobcompat::Budget.new
    explain_result = Jobcompat::Engine.new(base, head, budget: explain_budget).evaluate(with_explanations: true)
    assert_equal ["JC006"], explain_result[:findings].map { |item| item[:rule_id] }

    explanation = explain_result.fetch(:explanations).values.fetch(0)
    lines = explanation.evidence + [explanation.decision, explanation.boundary]
    reference_bytes = lines.sum(&:bytesize) + (lines.length + 2) * 8
    assert_equal 505, reference_bytes
    assert_equal 2_800, plain_budget.count(:derived_pair)
    assert_equal 3_321, explain_budget.count(:derived_pair)
    delta = explain_budget.count(:derived_pair) - plain_budget.count(:derived_pair)
    # 505 B for the Explanation strings + slots plus 16 B (2 slots) for the explanations Hash entry = 521 B.
    assert_equal reference_bytes + 16, delta

    # C1-V 4,096 B injected budget must succeed for both normal and --explain modes.
    [false, true].each do |mode|
      res = Jobcompat::Engine.new(base, head, budget: Jobcompat::Budget.new(derived_pair: 4_096)).evaluate(with_explanations: mode)
      assert_equal ["JC006"], res[:findings].map { |item| item[:rule_id] }
    end

    # Tight boundary: exact required derived_pair succeeds, 1 byte less fails closed with resource_limit.
    exact = explain_budget.count(:derived_pair)
    Jobcompat::Engine.new(base, head, budget: Jobcompat::Budget.new(derived_pair: exact)).evaluate(with_explanations: true)
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Engine.new(base, head, budget: Jobcompat::Budget.new(derived_pair: exact - 1)).evaluate(with_explanations: true)
    end
    assert_equal "resource_limit", error.category
  end

  def test_engine_and_explanation_precharge_aliases_jc005_unknown_locations_and_precedence
    # 1. alias_provenance separates 8-byte slots from string UTF-8 bytes.
    base_alias = source_snapshot(direct_job("TargetJob", "a") + "LegacyAlias = TargetJob\n", "base")
    head_alias = source_snapshot(direct_job("TargetJob", "a, b") + "LegacyAlias = TargetJob\n", "head")
    no_exp = Jobcompat::Budget.new
    Jobcompat::Engine.new(base_alias, head_alias, budget: no_exp).evaluate(with_explanations: false)
    with_exp = Jobcompat::Budget.new
    res = Jobcompat::Engine.new(base_alias, head_alias, budget: with_exp).evaluate(with_explanations: true)
    exp = res[:explanations].values.find { |item| item.evidence.any? { |line| line.start_with?("Alias (BASE):") } }
    refute_nil exp
    assert_operator with_exp.count(:derived_pair) - no_exp.count(:derived_pair), :<, 2_048

    # 2. JC005 explanation pre-charges multiple Class-object producer identities and known arities.
    head_jc005_src = direct_job("NewWorker", "*args") +
                     (1..6).map { |i| "AliasP#{i} = NewWorker\nAliasP#{i}.perform_async(#{(1..i).to_a.join(', ')})\n" }.join +
                     "Sidekiq::Client.push(\"class\" => \"NewWorker\", \"args\" => [1])\n"
    jc005_base = source_snapshot("# empty\n", "base")
    jc005_head = source_snapshot(head_jc005_src, "head")
    jc005_measure = Jobcompat::Budget.new
    jc005_res = Jobcompat::Engine.new(jc005_base, jc005_head, budget: jc005_measure).evaluate(with_explanations: true)
    assert_includes jc005_res[:findings].map { |f| f[:rule_id] }, "JC005"
    jc005_exact = jc005_measure.count(:derived_pair)
    Jobcompat::Engine.new(jc005_base, jc005_head, budget: Jobcompat::Budget.new(derived_pair: jc005_exact)).evaluate(with_explanations: true)
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Engine.new(jc005_base, jc005_head, budget: Jobcompat::Budget.new(derived_pair: jc005_exact - 1)).evaluate(with_explanations: true)
    end
    assert_equal "resource_limit", error.category

    # 3. Unknown alias chain explanation and multi-location flat_map pre-charge every chain byte and location slot.
    cycle_src = (0...20).map { |i| "ChainNode#{i} = ChainNode#{(i + 1) % 20}\n" }.join + "ChainNode0.perform_async(1)\n"
    cycle_base = source_snapshot("# empty\n", "base")
    cycle_head = source_snapshot(cycle_src, "head")
    cycle_measure = Jobcompat::Budget.new
    cycle_res = Jobcompat::Engine.new(cycle_base, cycle_head, budget: cycle_measure).evaluate(with_explanations: true)
    assert_equal ["JC007"], cycle_res[:findings].map { |f| f[:rule_id] }
    cycle_exact = cycle_measure.count(:derived_pair)
    Jobcompat::Engine.new(cycle_base, cycle_head, budget: Jobcompat::Budget.new(derived_pair: cycle_exact)).evaluate(with_explanations: true)
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Engine.new(cycle_base, cycle_head, budget: Jobcompat::Budget.new(derived_pair: cycle_exact - 1)).evaluate(with_explanations: true)
    end
    assert_equal "resource_limit", error.category

    # 4. JC001/JC003 precedence scan charges work per finding comparison.
    prec_base = source_snapshot(
      (1..4).map { |i| direct_job("Job#{i}", "a") + "Job#{i}.perform_async(1)\n" }.join,
      "base"
    )
    prec_head = source_snapshot(
      (1..4).map { |i| direct_job("Job#{i}", "a, b") + "Job#{i}.perform_async(1)\nJob#{i}.perform_async(1, 2, 3)\n" }.join,
      "head"
    )
    prec_measure = Jobcompat::Budget.new
    Jobcompat::Engine.new(prec_base, prec_head, budget: prec_measure).evaluate
    prec_work = prec_measure.count(:work)
    Jobcompat::Engine.new(prec_base, prec_head, budget: Jobcompat::Budget.new(work: prec_work)).evaluate
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Engine.new(prec_base, prec_head, budget: Jobcompat::Budget.new(work: prec_work - 1)).evaluate
    end
    assert_equal "resource_limit", error.category
  end

  def test_unknown_and_producer_location_expansions_precharge_work_before_flattening
    cycle_src = (0...12).map { |i| "LoopNode#{i} = LoopNode#{(i + 1) % 12}\n" }.join +
                (0...5).map { "LoopNode0.perform_async(1)\n" }.join
    base_snap = source_snapshot("# empty\n", "base")
    head_snap = source_snapshot(cycle_src, "head")

    error_zero = assert_raises(Jobcompat::Error) do
      Jobcompat::Engine.new(base_snap, head_snap, budget: Jobcompat::Budget.new(work: 0)).evaluate
    end
    assert_equal "resource_limit", error_zero.category

    work_entering_unknown = nil
    expanded_locations = 0
    active_budget = nil

    eng_hook = Module.new do
      define_method(:unknown_findings) do |**kwargs|
        if Thread.current[:test_track_loc_expand]
          work_entering_unknown = active_budget&.count(:work)
          expanded_locations = 0
        end
        super(**kwargs)
      end
    end
    Jobcompat::Engine.prepend(eng_hook)

    arr_hook = Module.new do
      define_method(:flat_map) do |&blk|
        res = super(&blk)
        if Thread.current[:test_track_loc_expand] && res.length >= 12 && res.all? { |x| x.is_a?(Jobcompat::Location) }
          expanded_locations += res.length
        end
        res
      end
      define_method(:concat) do |*others|
        if Thread.current[:test_track_loc_expand]
          others.each do |other|
            if other.is_a?(Array) && other.length >= 12 && other.all? { |x| x.is_a?(Jobcompat::Location) }
              expanded_locations += other.length
            end
          end
        end
        super(*others)
      end
    end
    Array.prepend(arr_hook)

    full_budget = Jobcompat::Budget.new
    active_budget = full_budget
    Thread.current[:test_track_loc_expand] = true
    full_result = begin
      Jobcompat::Engine.new(base_snap, head_snap, budget: full_budget).evaluate(with_explanations: true)
    ensure
      Thread.current[:test_track_loc_expand] = false
    end
    assert_equal 1, full_result[:findings].length
    assert_equal ["JC007"], full_result[:findings].map { |f| f[:rule_id] }.uniq

    # 1. Exact work boundary passes with identical findings/locations; exact - 1 fails with resource_limit.
    exact_work = full_budget.count(:work)
    exact_res = Jobcompat::Engine.new(base_snap, head_snap, budget: Jobcompat::Budget.new(work: exact_work)).evaluate(with_explanations: true)
    assert_equal full_result[:findings], exact_res[:findings]
    err_minus_one = assert_raises(Jobcompat::Error) do
      Jobcompat::Engine.new(base_snap, head_snap, budget: Jobcompat::Budget.new(work: exact_work - 1)).evaluate(with_explanations: true)
    end
    assert_equal "resource_limit", err_minus_one.category

    # 2. Budget sufficient to enter `consumer_alias` (2 units for 1 @names + 6 for `producers.length + 1` + 2 spare = 10),
    #    where `LoopNode0` has 12 + 5 * 13 = 77 locations, must fail BEFORE expanding any location array.
    expanded_locations = 0
    tight_alias_budget = Jobcompat::Budget.new(work: work_entering_unknown + 10)
    active_budget = tight_alias_budget
    Thread.current[:test_track_loc_expand] = true
    begin
      err_alias = assert_raises(Jobcompat::Error) do
        Jobcompat::Engine.new(base_snap, head_snap, budget: tight_alias_budget).evaluate
      end
      assert_equal "resource_limit", err_alias.category
      assert_equal 0, expanded_locations
    ensure
      Thread.current[:test_track_loc_expand] = false
    end

    # 3. Also verify unknown group `group.flat_map` pre-charges `evidence_count` BEFORE `flat_map` runs
    #    (using an unknown consumer contract with 15 reopened fragments -> 16 locations, 0 aliases).
    reopened_unknown = "class WideUnknownJob\n  include Sidekiq::Job\n  def perform(id:); end\nend\n" +
                       (1..15).map { "class WideUnknownJob\n  include Sidekiq::Job\nend\n" }.join
    u_base = source_snapshot("# empty\n", "base")
    u_head = source_snapshot(reopened_unknown, "head")
    u_measure = Jobcompat::Budget.new
    active_budget = u_measure
    Thread.current[:test_track_loc_expand] = true
    begin
      Jobcompat::Engine.new(u_base, u_head, budget: u_measure).evaluate
    ensure
      Thread.current[:test_track_loc_expand] = false
    end
    # Entering unknown_findings + 2 (@names) + 4 (roots * 4) + 1 (group.length) + 5 spare = +12 (< 16 evidence locations):
    # must reject BEFORE `group.flat_map` expands the 17 locations!
    expanded_locations = 0
    u_tight = Jobcompat::Budget.new(work: work_entering_unknown + 12)
    active_budget = u_tight
    Thread.current[:test_track_loc_expand] = true
    begin
      err_group = assert_raises(Jobcompat::Error) do
        Jobcompat::Engine.new(u_base, u_head, budget: u_tight).evaluate
      end
      assert_equal "resource_limit", err_group.category
      assert_equal 0, expanded_locations
    ensure
      Thread.current[:test_track_loc_expand] = false
    end

    # 4. Also verify sibling `Engine#resolve` pre-charges `extra_locations` BEFORE concatenating binding locations onto calls.
    expanded_locations = 0
    Thread.current[:test_track_loc_expand] = true
    begin
      # 12 aliases + 5 calls => count = 17 => count * 8 = 136, plus 5 * 24 = 120 => 256 base work before first call's extra_locations (12)
      err_resolve = assert_raises(Jobcompat::Error) do
        Jobcompat::Engine.new(base_snap, head_snap, budget: Jobcompat::Budget.new(work: 265))
      end
      assert_equal "resource_limit", err_resolve.category
      assert_equal 0, expanded_locations
    ensure
      Thread.current[:test_track_loc_expand] = false
    end
  end

  def test_arity_group_and_unknown_grouping_sorts_charge_work_before_comparison
    arities_desc = [7, 6, 5, 4, 3, 2, 1, 0]
    arities_asc  = arities_desc.reverse
    calls_for = lambda do |order|
      order.map { |n| "MultiArityJob.perform_async(#{(1..n).to_a.join(', ')})\n" }.join
    end

    base_desc = source_snapshot(direct_job("MultiArityJob", "*args") + calls_for.call(arities_desc), "base")
    base_asc  = source_snapshot(direct_job("MultiArityJob", "*args") + calls_for.call(arities_asc), "base")
    head_desc = source_snapshot(direct_job("MultiArityJob", "a, b, c, d, e, f, g, h") + calls_for.call([5, 4, 3, 2, 1, 0]), "head")
    head_asc  = source_snapshot(direct_job("MultiArityJob", "a, b, c, d, e, f, g, h") + calls_for.call([0, 1, 2, 3, 4, 5]), "head")

    # 1. Deterministic ordering of findings and producer_arities is identical regardless of call order.
    b_desc = Jobcompat::Budget.new
    b_asc  = Jobcompat::Budget.new
    res_desc = Jobcompat::Engine.new(base_desc, head_desc, budget: b_desc).evaluate
    res_asc  = Jobcompat::Engine.new(base_asc, head_asc, budget: b_asc).evaluate
    assert_equal (0..7).to_a, res_desc[:findings].select { |f| f[:rule_id] == "JC001" }.map { |f| f[:payload_arity] }
    assert_equal res_desc[:findings].map { |f| [f[:rule_id], f[:payload_arity], f[:directions]] },
                 res_asc[:findings].map { |f| [f[:rule_id], f[:payload_arity], f[:directions]] }
    assert_equal (0..7).to_a, res_desc[:workers].first[:producer_arities][:base]
    assert_equal (0..5).to_a, res_desc[:workers].first[:producer_arities][:head]
    assert_equal res_desc[:workers].first[:producer_arities], res_asc[:workers].first[:producer_arities]

    # 2. Instrument sorted_arity_groups directly: preparation work + retention slots (3 * k)
    #    are charged BEFORE sorting, and each comparator invocation charges 1 :work unit BEFORE `<=>`.
    engine = Jobcompat::Engine.new(base_desc, head_desc, budget: Jobcompat::Budget.new)
    sort_budget = engine.instance_variable_get(:@budget)
    groups = (0..7).to_a.reverse.to_h { |n| [n, [:call]] }
    work_before = sort_budget.count(:work)
    bytes_before = sort_budget.count(:derived_pair)
    sorted_pairs = engine.send(:sorted_arity_groups, groups)
    assert_equal (0..7).to_a, sorted_pairs.map(&:first)
    # Preparation work is 8 (`groups.length`), plus >= 7 comparator comparisons (>= 15 work units),
    # and retention is 3 * 8 = 24 slots = 192 B.
    sort_work_used = sort_budget.count(:work) - work_before
    assert_operator sort_work_used, :>=, 15
    assert_equal 24 * 8, sort_budget.count(:derived_pair) - bytes_before

    # Insufficient work budget rejects before/during arity comparator without completing sort.
    tight_engine = Jobcompat::Engine.new(base_desc, head_desc, budget: Jobcompat::Budget.new)
    tight_sort_b = Jobcompat::Budget.new(work: 10)
    tight_engine.instance_variable_set(:@budget, tight_sort_b)
    err = assert_raises(Jobcompat::Error) { tight_engine.send(:sorted_arity_groups, groups) }
    assert_equal "resource_limit", err.category

    # Exact end-to-end work & derived_pair boundary on multi-arity Engine evaluation.
    exact_w = b_desc.count(:work)
    exact_d = b_desc.count(:derived_pair)
    Jobcompat::Engine.new(base_desc, head_desc, budget: Jobcompat::Budget.new(work: exact_w, derived_pair: exact_d)).evaluate
    assert_equal "resource_limit", assert_raises(Jobcompat::Error) {
      Jobcompat::Engine.new(base_desc, head_desc, budget: Jobcompat::Budget.new(work: exact_w - 1)).evaluate
    }.category
    assert_equal "resource_limit", assert_raises(Jobcompat::Error) {
      Jobcompat::Engine.new(base_desc, head_desc, budget: Jobcompat::Budget.new(derived_pair: exact_d - 1)).evaluate
    }.category

    # 3. Unknown structural grouping charges work proportional to nested fingerprint structure BEFORE group_by.
    short_unknown = source_snapshot("dyn.perform_async(1)\ndyn.perform_async(1)\n", "head")
    wide_args = (1..25).map { |i| "arg_#{i}" }.join(", ")
    wide_unknown  = source_snapshot("dyn.perform_async(#{wide_args})\ndyn.perform_async(#{wide_args})\n", "head")
    empty_base = source_snapshot("# empty\n", "base")
    b_short = Jobcompat::Budget.new
    b_wide  = Jobcompat::Budget.new
    res_short = Jobcompat::Engine.new(empty_base, short_unknown, budget: b_short).evaluate
    res_wide  = Jobcompat::Engine.new(empty_base, wide_unknown, budget: b_wide).evaluate
    assert_equal %w[JC007 JC007], res_short[:findings].map { |f| f[:rule_id] }
    assert_equal %w[JC007 JC007], res_wide[:findings].map { |f| f[:rule_id] }
    assert_operator b_wide.count(:work), :>, b_short.count(:work) + 200
  end

  # Structural nodes and stacked lists, counted independently of the product code.
  def structure_size(value)
    return [1, 0] unless value.is_a?(Array)
    value.map { |item| structure_size(item) }.reduce([1, value.empty? ? 0 : 1]) { |total, size| [total[0] + size[0], total[1] + size[1]] }
  end

  # Runs the structural walk and records, in order, each admitted slot, each
  # child read, and each native call that adds references to a list.
  def walk_structure(value, **limits)
    events = []
    watch = lambda do |list|
      next unless list.is_a?(Array)
      list.each(&watch)
      list.define_singleton_method(:each) { |&block| super() { |item| events << :read; block.call(item) } }
    end
    copy = Marshal.load(Marshal.dump(value))
    watch.call(copy)
    budget = Jobcompat::Budget.new(**limits)
    budget.define_singleton_method(:retain_pair) { |slots, *strings| super(slots, *strings).tap { events.concat([:slot] * slots) } }
    engine = Jobcompat::Engine.allocate
    engine.instance_variable_set(:@budget, budget)
    copies = %i[push << append concat + dup replace unshift insert map flat_map flatten to_a]
    trace = TracePoint.new(:c_call) do |event|
      events << [:copy, event.method_id] if event.path.end_with?("/lib/jobcompat/engine.rb") && copies.include?(event.method_id)
    end
    outcome = begin
      trace.enable(target_thread: Thread.current) { engine.send(:charge_structural_work, copy) }
      "completed"
    rescue Jobcompat::Error => error
      error.category
    end
    [outcome, events, budget]
  end

  def test_structural_walk_admits_work_and_slots_before_touching_children
    deep = 2_000.times.reduce(["leaf"]) { |inner, _| [inner] }
    structures = {
      scalar: "leaf", empty: [], single: ["leaf"], v4_counterexample: ["head", %w[AlphaJob perform], "call"],
      several: [["a"], [], ["b", ["c"]], nil, :d], wide: (1..500).to_a, wide_lists: (1..300).map { |item| [item] }, deep: deep
    }
    structures.each do |label, structure|
      nodes, lists = structure_size(structure)
      # Per node: this walk, and at most three visits in each of the two
      # groupings that follow it.
      work = 7 * nodes
      bytes = 8 * lists
      outcome, events, budget = walk_structure(structure)
      assert_equal "completed", outcome, label
      assert_equal [work, bytes], [budget.count(:work), budget.count(:derived_pair)], label
      assert_equal 0, budget.count(:derived_revision), label
      assert_equal nodes - 1, events.count(:read), label
      # The root frame takes the first slot. Every later frame is one single
      # push that directly follows its own admitted slot.
      assert_equal [[:copy, :push]] * [lists - 1, 0].max, events.grep(Array), label
      events.each_with_index { |event, index| assert_equal :slot, events[index - 1], label if event.is_a?(Array) }

      assert_equal "completed", walk_structure(structure, work: work, derived_pair: bytes).first, label
      assert_equal "resource_limit", walk_structure(structure, work: work - 1).first, label
      assert_equal "resource_limit", walk_structure(structure, derived_pair: bytes - 1).first, label if bytes.positive?

      outcome, events, = walk_structure(structure, work: 0)
      assert_equal ["resource_limit", []], [outcome, events], label
      next unless bytes.positive?
      outcome, events, = walk_structure(structure, derived_pair: 0)
      assert_equal ["resource_limit", []], [outcome, events], label
    end
  end

  def test_structural_walk_copies_no_reference_when_the_next_admission_fails
    structure = ["head", %w[AlphaJob perform], "call"]
    # The root alone is admitted: no child is read and none is stacked.
    [7, 27].each { |work| assert_equal ["resource_limit", [:slot]], walk_structure(structure, work: work).first(2) }
    # All three children are admitted; the nested list's own children are not.
    outcome, events, = walk_structure(structure, work: 28)
    assert_equal ["resource_limit", [:slot, :read, :read, :slot, [:copy, :push], :read]], [outcome, events]
    # No slot for the nested list: it is read but never stacked.
    outcome, events, = walk_structure(structure, derived_pair: 8)
    assert_equal ["resource_limit", [:slot, :read, :read]], [outcome, events]
  end

  def test_unknown_groupings_never_visit_a_fingerprint_more_often_than_admitted
    # Nine or more distinct roots make Ruby hash the first keys once more.
    [[1, 1], [8, 1], [9, 1], [40, 1], [9, 5], [1, 30]].each do |distinct, copies|
      source = (1..distinct).map { |index| "dyn.perform_async(#{index}, [1])\n" * copies }.join
      base, head = %w[base head].map { |label| source_snapshot(source, label) }
      visits = Hash.new(0)
      watch = lambda do |list|
        next unless list.is_a?(Array)
        list.each(&watch)
        %i[hash eql?].each { |name| list.define_singleton_method(name) { |*args| visits[object_id] += 1; super(*args) } }
      end
      (base.calls + head.calls).each { |call| watch.call(call.fingerprint_parts) }
      refute_empty Jobcompat::Engine.new(base, head).evaluate[:findings]
      # A key kept by the Hash is also the target of each later comparison, and
      # that visit belongs to the root being compared.
      roots = base.calls.length + head.calls.length
      total = (base.calls + head.calls).sum { |call| visits[call.fingerprint_parts.object_id] }
      assert_operator total, :>, 0
      assert_operator total, :<=, (Jobcompat::Engine::STRUCTURAL_VISITS - 1) * roots, [distinct, copies].inspect
    end
  end

  def test_unknown_grouping_is_exact_at_its_structural_budgets
    source = "dyn.perform_async(1)\ndyn.perform_async(1)\nother.perform_async([1, [2, 3]])\n"
    empty = source_snapshot("# empty\n", "base")
    head = source_snapshot(source, "head")
    measured = Jobcompat::Budget.new
    result = Jobcompat::Engine.new(empty, head, budget: measured).evaluate
    assert_equal %w[JC007] * 3, result[:findings].map { |item| item[:rule_id] }
    assert_equal [1, 2, 3], result[:findings].map { |item| item[:locations].first.line }
    limits = {work: measured.count(:work), derived_pair: measured.count(:derived_pair)}
    assert_equal result, Jobcompat::Engine.new(empty, head, budget: Jobcompat::Budget.new(**limits)).evaluate
    limits.each do |name, limit|
      error = assert_raises(Jobcompat::Error) do
        Jobcompat::Engine.new(empty, head, budget: Jobcompat::Budget.new(name => limit - 1)).evaluate
      end
      assert_equal "resource_limit", error.category
    end
  end

  def test_derived_producers_and_findings_charge_pair_facts_before_construction
    producer_builds = 0
    finding_builds = 0
    hook = Module.new do
      define_method(:build_producer_record) do |*args|
        producer_builds += 1 if Thread.current[:test_track_engine_facts]
        super(*args)
      end
      define_method(:build_finding_record) do |*args|
        finding_builds += 1 if Thread.current[:test_track_engine_facts]
        super(*args)
      end
    end
    Jobcompat::Engine.prepend(hook)

    # 1. C1-V3 counterexamples: facts_pair: 0 rejects BEFORE build_producer_record or build_finding_record runs.
    prod_base = source_snapshot(direct_job("ExampleJob", "id") + "ExampleJob.perform_async(1)\n", "base")
    prod_head = source_snapshot(direct_job("ExampleJob", "id"), "head")
    jc006_base = source_snapshot(direct_job("ExampleJob", "id = nil"), "base")
    jc006_head = source_snapshot(direct_job("ExampleJob", "id"), "head")

    Thread.current[:test_track_engine_facts] = true
    begin
      producer_builds = 0
      err_prod = assert_raises(Jobcompat::Error) do
        Jobcompat::Engine.new(prod_base, prod_head, budget: Jobcompat::Budget.new(facts_pair: 0))
      end
      assert_equal "resource_limit", err_prod.category
      assert_equal "Analysis exceeds the pair fact limit of 0.", err_prod.message
      assert_equal 0, producer_builds

      finding_builds = 0
      err_find = assert_raises(Jobcompat::Error) do
        Jobcompat::Engine.new(jc006_base, jc006_head, budget: Jobcompat::Budget.new(facts_pair: 0)).evaluate
      end
      assert_equal "resource_limit", err_find.category
      assert_equal "Analysis exceeds the pair fact limit of 0.", err_find.message
      assert_equal 0, finding_builds
    ensure
      Thread.current[:test_track_engine_facts] = false
    end

    # 2. Comprehensive distinction check:
    #    - 2 qualifying producers in base (`ExampleJob.perform_async(1)` + `ExampleJob.perform_async(1, 2)`) -> +2 facts
    #    - 1 unrecognized static non-Sidekiq call (`UnrelatedConst.perform_async(1)`) skipped by filter -> +0 facts
    #    - 3 qualifying producers in head (`ExampleJob.perform_async(1)`, `ExampleJob.perform_async(1, 2, 3)`,
    #      and `dyn.perform_async(1)` on 2 lines with identical statement fingerprint -> 2 producer records, 1 grouped JC007 finding!) -> +4 facts
    #    - Findings constructed:
    #      * JC001 for arity 1 (head also emits arity 1, so JC003 for arity 1 is deduplicated -> +1 fact, NOT 2!)
    #      * JC003 for arity 3 -> +1 fact
    #      * JC007 grouping the 2 `dyn.perform_async(1)` roots across base & head -> 1 JC007 finding (+1 fact; intermediate roots charge 0 facts!)
    #      (Wait: two `dyn.perform_async(1)` on separate lines in head have `ordered.length == 2` so 2 JC007 findings;
    #       whereas `dyn.perform_async(1)` once in base + once in head share `[parts, 1, 1]` and group into 1 JC007 finding!)
    complex_base = source_snapshot(
      direct_job("ExampleJob", "a, b = nil") +
      "ExampleJob.perform_async(1)\nExampleJob.perform_async(1, 2)\nUnrelatedConst.perform_async(1)\ndyn.perform_async(1)\n",
      "base"
    )
    complex_head = source_snapshot(
      direct_job("ExampleJob", "a, b") +
      "ExampleJob.perform_async(1)\nExampleJob.perform_async(1, 2, 3)\ndyn.perform_async(1)\n",
      "head"
    )

    measure_b = Jobcompat::Budget.new
    measure_b.open_revision("base")
    measure_b.fact(2)
    measure_b.open_revision("head")
    measure_b.fact(3)
    rev_snapshot = [measure_b.count(:facts_revision), measure_b.count(:derived_revision)]
    pair_before = measure_b.count(:facts_pair)
    assert_equal 5, pair_before

    producer_builds = 0
    finding_builds = 0
    Thread.current[:test_track_engine_facts] = true
    res = begin
      Jobcompat::Engine.new(complex_base, complex_head, budget: measure_b).evaluate(with_explanations: true)
    ensure
      Thread.current[:test_track_engine_facts] = false
    end

    # 3 base producers + 3 head producers = 6 derived producers;
    # 2 intermediate unknown roots (base + head `dyn.perform_async(1)`) merge into 1 JC007 finding -> 3 derived findings (JC001, JC003, JC007) = 9 pair facts!
    assert_equal %w[JC001 JC003 JC007], res[:findings].map { |f| f[:rule_id] }
    assert_equal 6, producer_builds
    assert_equal 3, finding_builds
    expected_engine_facts = producer_builds + finding_builds
    assert_equal 9, expected_engine_facts
    assert_equal pair_before + expected_engine_facts, measure_b.count(:facts_pair)
    # Revision-scoped ledgers are completely untouched by Engine.
    assert_equal rev_snapshot, [measure_b.count(:facts_revision), measure_b.count(:derived_revision)]

    # Exact pair fact budget succeeds; exact - 1 rejects BEFORE building the final finding!
    exact_res = Jobcompat::Engine.new(complex_base, complex_head, budget: Jobcompat::Budget.new(facts_pair: expected_engine_facts)).evaluate
    assert_equal res[:findings], exact_res[:findings]

    finding_builds = 0
    Thread.current[:test_track_engine_facts] = true
    begin
      err_m1 = assert_raises(Jobcompat::Error) do
        Jobcompat::Engine.new(complex_base, complex_head, budget: Jobcompat::Budget.new(facts_pair: expected_engine_facts - 1)).evaluate
      end
      assert_equal "resource_limit", err_m1.category
      assert_equal 2, finding_builds
    ensure
      Thread.current[:test_track_engine_facts] = false
    end

    # 3. Suppressed findings are still charged at construction time (cannot bypass facts_pair via ignore rules),
    #    and suppression aggregation is preserved when within budget.
    Dir.mktmpdir do |dir|
      system("git", "-C", dir, "init", "-q", exception: true)
      system("git", "-C", dir, "config", "user.email", "test@example.com", exception: true)
      system("git", "-C", dir, "config", "user.name", "Test", exception: true)
      File.write(File.join(dir, ".jobcompat.yml"), <<~YAML)
        version: 1
        ignore:
          - rule: JC006
            worker: ExampleJob
            reason: drained before deploy
      YAML
      File.write(File.join(dir, "job.rb"), direct_job("ExampleJob", "id = nil"))
      system("git", "-C", dir, "add", ".", exception: true)
      system("git", "-C", dir, "commit", "-q", "-m", "base", exception: true)
      base_sha = `git -C "#{dir}" rev-parse HEAD`.strip
      File.write(File.join(dir, "job.rb"), direct_job("ExampleJob", "id"))
      system("git", "-C", dir, "add", ".", exception: true)
      system("git", "-C", dir, "commit", "-q", "-m", "head", exception: true)
      head_sha = `git -C "#{dir}" rev-parse HEAD`.strip

      # SnapshotBuilder charges 6 facts for base + 6 facts for head = 12 pair facts;
      # the suppressed JC006 finding still constructs 1 derived finding (+1 = 13 pair facts).
      orig_budget_new = Jobcompat::Budget.method(:new)
      Jobcompat::Budget.define_singleton_method(:new) { |**kw| orig_budget_new.call(facts_pair: 12, **kw) }
      begin
        out_fail = StringIO.new
        err_fail = StringIO.new
        code_fail = Jobcompat::CLI.start(["check", "--base", base_sha, "--head", head_sha, "--format", "json"], stdout: out_fail, stderr: err_fail, directory: dir)
        assert_equal 2, code_fail
        parsed_fail = JSON.parse(out_fail.string)
        assert_equal "failed", parsed_fail["status"]
        assert_equal ["resource_limit"], parsed_fail["diagnostics"].map { |d| d["category"] }
      ensure
        Jobcompat::Budget.define_singleton_method(:new, orig_budget_new)
      end

      Jobcompat::Budget.define_singleton_method(:new) { |**kw| orig_budget_new.call(facts_pair: 13, **kw) }
      begin
        out_ok = StringIO.new
        err_ok = StringIO.new
        code_ok = Jobcompat::CLI.start(["check", "--base", base_sha, "--head", head_sha, "--format", "json"], stdout: out_ok, stderr: err_ok, directory: dir)
        assert_equal 0, code_ok
        parsed_ok = JSON.parse(out_ok.string)
        assert_empty parsed_ok["findings"]
        assert_equal [{"rule_id" => "JC006", "worker" => "ExampleJob", "reason" => "drained before deploy", "finding_count" => 1}],
                     parsed_ok["suppressions"]
      ensure
        Jobcompat::Budget.define_singleton_method(:new, orig_budget_new)
      end
    end
  end
end
