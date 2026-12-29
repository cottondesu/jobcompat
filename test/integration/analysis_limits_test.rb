# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/temporary_repository"
require_relative "../support/source_snapshot"

class AnalysisLimitsTest < Minitest::Test
  include TemporaryRepository

  LIB = File.expand_path("../../lib", __dir__)
  EXE = File.expand_path("../../exe/jobcompat", __dir__)
  Entry = Struct.new(:path, :size)

  class << self
    attr_accessor :record_constructions
  end
  self.record_constructions = 0
  [Jobcompat::ConstantBinding, Jobcompat::AliasCandidate, Jobcompat::Fragment,
   Jobcompat::Perform, Jobcompat::Call, Jobcompat::Unknown, Jobcompat::Contract].each do |record|
    record.singleton_class.prepend(Module.new do
      define_method(:new) do |*args, **kwargs, &block|
        AnalysisLimitsTest.record_constructions += 1
        super(*args, **kwargs, &block)
      end
    end)
  end
  Jobcompat::Contract.prepend(Module.new do
    define_method(:with) do |**kwargs|
      before = AnalysisLimitsTest.record_constructions
      result = super(**kwargs)
      AnalysisLimitsTest.record_constructions += 1 if AnalysisLimitsTest.record_constructions == before
      result
    end
  end)
  Jobcompat::DefinedConstantIndex.prepend(Module.new do
    define_method(:add) do |*args, **kwargs, &block|
      AnalysisLimitsTest.record_constructions += 1
      super(*args, **kwargs, &block)
    end
  end)

  class FakeRepo
    attr_reader :sources, :sizes, :requested

    def initialize(sources, sizes = {})
      @sources = sources
      @sizes = sizes
      @requested = []
    end

    def entries(_sha)
      @sources.keys.sort.map { |path| Jobcompat::TreeEntry.new(path, "0" * 40, @sizes.fetch(path, @sources[path].bytesize)) }
    end

    def each_blob(entries)
      entries.each do |entry|
        @requested << entry.path
        break if yield(entry, @sources.fetch(entry.path)) == :stop
      end
    end
  end

  # `sha` is the resolved commit SHA the CLI passes after `GitRepository#resolve`.
  # A real repository needs it: Git resolves reference names by exact case on a
  # case-sensitive file system, so the label "head" is not a revision there.
  def build(repo, label: "head", sha: label, budget: Jobcompat::Budget.new)
    Jobcompat::SnapshotBuilder.new(repo, Jobcompat::Config.defaults, budget: budget).build(label, label, sha)
  end

  def resource_limit(**limits)
    repo = yield
    error = assert_raises(Jobcompat::Error) { build(repo, budget: Jobcompat::Budget.new(**limits)) }
    assert_equal "resource_limit", error.category
    error
  end

  def run_cli(dir, *arguments, env: {})
    Open3.capture3(env, RbConfig.ruby, "-I#{LIB}", EXE, "check", *arguments, chdir: dir)
  end

  def with_fixture(extra_head_files)
    with_repository do |dir|
      base = commit(dir, "app/other.rb" => "# fixture\n")
      commit(dir, extra_head_files)
      yield dir, base
    end
  end

  def test_blob_over_the_per_file_limit_fails_closed
    big = {"app/big.rb" => "#" * 1_048_576 + "\n"}
    message = "Blob exceeds the per-file limit of 1048576 bytes."
    with_fixture(big) do |dir, base|
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      assert_empty error
      assert_equal "failed", data["status"]
      assert_equal [], data["findings"]
      assert_equal [], data["suppressions"]
      assert_equal [], data["workers"]
      assert_nil data["summary"]
      assert_equal ["resource_limit"], data["diagnostics"].map { |item| item["category"] }
      assert_equal [message], data["diagnostics"].map { |item| item["message"] }
      out, err, status = check(dir, base)
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_equal "resource_limit: #{message}\n", err
    end
    with_fixture(big.merge("app/export_job.rb" => worker + "ExportJob.perform_async(1)\n")) do |dir, base|
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      assert_equal "failed", data["status"]
      assert_equal [], data["findings"]
    end
  end

  def test_ordinary_large_files_are_still_analysed
    with_fixture("app/large.rb" => "#" * 524_288 + "\n") do |dir, base|
      data, error, code = json_check(dir, base)
      assert_equal 0, code, error
      assert_equal "completed", data["status"]
      assert_equal 2, data["summary"]["files_scanned"]["head"]
    end
  end

  def test_deep_nesting_is_a_resource_limit_without_a_stack_trace
    deep = "a = " + "(" * 5_000 + "1" + ")" * 5_000 + "\n"
    with_fixture("app/deep.rb" => deep) do |dir, base|
      out, err, status = check(dir, base)
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_equal "resource_limit: Source nesting exceeds the depth limit of 128.\n", err
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      assert_equal ["resource_limit"], data["diagnostics"].map { |item| item["category"] }
    end
  end

  def test_system_stack_error_is_a_fixed_internal_error
    with_fixture("app/job.rb" => worker) do |dir, base|
      Dir.mktmpdir do |stub_dir|
        stub = File.join(stub_dir, "stack_error.rb")
        File.write(stub, <<~RUBY)
          require "jobcompat"
          Jobcompat::Analyzer.class_eval do
            def walk(*) = raise SystemStackError, "sensitive stack detail"
          end
        RUBY
        out, err, status = run_cli(dir, "--base", base, "--format", "json", env: {"RUBYOPT" => "-r#{stub}"})
        assert_equal 2, status.exitstatus
        assert_empty err
        data = JSON.parse(out)
        assert_equal "failed", data["status"]
        assert_equal ["internal_error"], data["diagnostics"].map { |item| item["category"] }
        assert_equal ["Internal analysis error."], data["diagnostics"].map { |item| item["message"] }
        refute_includes out, "sensitive stack detail"
      end
    end
  end

  def test_syntax_diagnostics_are_capped_with_one_notification
    with_fixture("app/broken.rb" => "def broken(\n" * 1_200) do |dir, base|
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      diagnostics = data["diagnostics"]
      assert_equal 1_001, diagnostics.length
      assert_equal ["parse_error"], diagnostics.map { |item| item["category"] }.uniq
      notifications = diagnostics.select { |item| item["message"].include?("syntax diagnostics limit reached") }
      assert_equal 1, notifications.length
      assert_match(/further diagnostics omitted\z/, notifications.first["message"])
      assert data.to_json.bytesize < 1_048_576
    end
  end

  def test_ast_depth_limit
    deep = "a = " + "(" * 12 + "1" + ")" * 12 + "\n"
    error = resource_limit(ast_depth: 10) { FakeRepo.new({"app/a.rb" => deep}) }
    assert_equal "Source nesting exceeds the depth limit of 10.", error.message
    assert build(FakeRepo.new({"app/a.rb" => deep}))
  end

  def test_walk_visit_and_lex_limits_are_per_file
    error = resource_limit(walk_visits: 5) { FakeRepo.new({"app/job.rb" => worker}) }
    assert_equal "Analysis exceeds the per-file visit limit of 5.", error.message
    calling = worker + "ExportJob.perform_async(1)\n"
    error = resource_limit(lex_bytes_file: 10) { FakeRepo.new({"app/job.rb" => calling}) }
    assert_equal "Lexing exceeds the per-file limit of 10 bytes.", error.message
    assert build(FakeRepo.new({"app/job.rb" => calling}))
  end

  def test_fact_limit_stops_before_the_next_record
    repo = FakeRepo.new({"app/a.rb" => "A1 = 1\n" * 3})
    before = AnalysisLimitsTest.record_constructions
    error = resource_limit(facts_revision: 5) { repo }
    assert_equal "Analysis exceeds the per-revision fact limit of 5.", error.message
    assert_equal 5, AnalysisLimitsTest.record_constructions - before
    assert_equal ["app/a.rb"], repo.requested
  end

  def test_retained_data_limit
    error = resource_limit(derived_revision: 100) { FakeRepo.new({"app/job.rb" => worker}) }
    assert_equal "Analysis exceeds the per-revision retained-data limit of 100 bytes.", error.message
  end

  def test_pair_limits_span_base_and_head
    repo = FakeRepo.new({"app/a.rb" => "A = 1\n"})
    measure = Jobcompat::Budget.new
    build(repo, label: "base", budget: measure)
    build(repo, label: "head", budget: measure)
    one = measure.count(:derived_pair)
    budget = Jobcompat::Budget.new(derived_pair: one - 1)
    build(repo, label: "base", budget: budget)
    error = assert_raises(Jobcompat::Error) { build(repo, label: "head", budget: budget) }
    assert_equal "resource_limit", error.category
    assert_equal "Analysis exceeds the pair retained-data limit of #{one - 1} bytes.", error.message
    budget = Jobcompat::Budget.new(facts_pair: 3)
    build(repo, label: "base", budget: budget)
    error = assert_raises(Jobcompat::Error) { build(repo, label: "head", budget: budget) }
    assert_equal "Analysis exceeds the pair fact limit of 3.", error.message
  end

  def test_selected_source_limit_is_checked_before_reading
    source = {"app/a.rb" => "x = 1\n"}
    assert_equal ["app/a.rb"], build(FakeRepo.new(source, {"app/a.rb" => 10}), budget: Jobcompat::Budget.new(selected_bytes: 10)).tracked_ruby.map(&:path)
    repo = FakeRepo.new(source, {"app/a.rb" => 10})
    error = assert_raises(Jobcompat::Error) { build(repo, budget: Jobcompat::Budget.new(selected_bytes: 9)) }
    assert_equal "resource_limit", error.category
    assert_equal "Selected source exceeds the per-revision limit of 9 bytes.", error.message
    assert_empty repo.requested
  end

  def test_presence_pass_applies_the_blob_limit_in_all_modes
    with_repository do |dir|
      head = commit(dir, "app/other.rb" => "# f\n", "vendor/big.rb" => "class ExportJob; end\n")
      budget = Jobcompat::Budget.new(blob_bytes: 8)
      repository = Jobcompat::GitRepository.new(dir, budget: budget)
      snapshot = build(repository, sha: head, budget: budget)
      [false, true].each do |gate|
        error = assert_raises(Jobcompat::Error) { snapshot.check_presence(["ExportJob"], repository, Jobcompat::Config.defaults, budget: budget, gate: gate) }
        assert_equal "resource_limit", error.category
        assert_equal "Blob exceeds the per-file limit of 8 bytes.", error.message
      end
    end
  end

  def presence_fixture(entries, contents)
    repository = Object.new
    repository.define_singleton_method(:each_blob) do |list, &consumer|
      list.each { |entry| break if consumer.call(entry, contents.fetch(entry.path)) == :stop }
    end
    [Jobcompat::RevisionSnapshot.new(label: "head", ref: "head", sha: "head", workers: {}, calls: [], unknowns: [],
                                     index: Jobcompat::DefinedConstantIndex.new, files_scanned: 0, tracked_ruby: entries), repository]
  end

  def test_syntax_overflow_notification_is_once_per_build
    sources = {"app/a.rb" => "def a(\n" * 700, "app/b.rb" => "def b(\n" * 700}
    error = assert_raises(Jobcompat::Error) { build(FakeRepo.new(sources)) }
    assert_equal "parse_error", error.category
    assert_equal 1_001, error.diagnostics.length
    notifications = error.diagnostics.select { |item| item[:message].include?("syntax diagnostics limit reached") }
    assert_equal ["app/a.rb: syntax diagnostics limit reached; 1802 further diagnostics omitted"], notifications.map { |item| item[:message] }
    assert_equal "app/a.rb", error.diagnostics.last[:location][:path]
    assert_equal 1802, error.omitted_diagnostics
  end

  def test_syntax_overflow_notification_is_once_per_invocation_across_revisions
    with_repository do |dir|
      base = commit(dir, "app/a.rb" => "def a(\n" * 300)
      commit(dir, "app/b.rb" => "def b(\n" * 300)
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      diagnostics = data["diagnostics"]
      assert_equal 1_001, diagnostics.length
      notifications = diagnostics.select { |item| item["message"].include?("syntax diagnostics limit reached") }
      assert_equal ["app/a.rb: syntax diagnostics limit reached; 803 further diagnostics omitted"], notifications.map { |item| item["message"] }
      assert_equal ["base", "head"], diagnostics.map { |item| item["location"]["revision"] }.uniq
      _, err, status = run_cli(dir, "--base", base, "--format", "text")
      assert_equal 2, status.exitstatus
      assert_equal 1, err.scan("syntax diagnostics limit reached").length
    end
  end

  def test_constant_helpers_are_visits_of_the_walk_budget
    flat = worker + "ExportJob.perform_async(1)\n"
    nested = worker + "((((((((ExportJob)))))))).perform_async(1)\n"
    visits = lambda do |source|
      measure = Jobcompat::Budget.new
      build(FakeRepo.new({"app/job.rb" => source}), budget: measure)
      measure.count(:walk_visits)
    end
    used = visits.call(nested)
    # Unwrapping the receiver's parentheses is one charged visit per step.
    assert_operator used, :>=, visits.call(flat) + 8
    build(FakeRepo.new({"app/job.rb" => nested}), budget: Jobcompat::Budget.new(walk_visits: used))
    error = assert_raises(Jobcompat::Error) { build(FakeRepo.new({"app/job.rb" => nested}), budget: Jobcompat::Budget.new(walk_visits: used - 1)) }
    assert_equal "resource_limit", error.category
    assert_equal "Analysis exceeds the per-file visit limit of #{used - 1}.", error.message
  end

  def test_every_lexed_slice_is_charged_to_the_file_limit
    source = worker + "ExportJob.perform_async(1)\n"
    measure = Jobcompat::Budget.new
    build(FakeRepo.new({"app/job.rb" => source}), budget: measure)
    used = measure.count(:lex_bytes_file)
    build(FakeRepo.new({"app/job.rb" => source}), budget: Jobcompat::Budget.new(lex_bytes_file: used))
    error = assert_raises(Jobcompat::Error) { build(FakeRepo.new({"app/job.rb" => source}), budget: Jobcompat::Budget.new(lex_bytes_file: used - 1)) }
    assert_equal "Lexing exceeds the per-file limit of #{used - 1} bytes.", error.message
  end

  def test_revisions_keep_separate_per_revision_ledgers
    repo = FakeRepo.new({"app/job.rb" => worker})
    budget = Jobcompat::Budget.new
    build(repo, label: "base", budget: budget)
    base = budget.count(:facts_revision)
    build(repo, label: "head", budget: budget)
    assert_equal base, budget.count(:facts_revision)
    assert_equal 2 * base, budget.count(:facts_pair)
    budget.open_revision("base")
    assert_equal base, budget.count(:facts_revision)
  end

  def test_presence_check_continues_its_own_revision_ledger
    budget = Jobcompat::Budget.new
    budget.open_revision("head")
    budget.fact
    head = budget.count(:facts_revision)
    budget.open_revision("base")
    budget.fact
    base = budget.count(:facts_revision)
    entries = [Entry.new("vendor/definition.rb", 20)]
    snapshot, repository = presence_fixture(entries, {"vendor/definition.rb" => "class ExportJob; end\n"})
    snapshot.check_presence(["ExportJob"], repository, Jobcompat::Config.defaults, budget: budget)
    assert_operator budget.count(:facts_revision), :>, head
    budget.open_revision("base")
    assert_equal base, budget.count(:facts_revision)
  end

  def test_presence_index_scans_are_charged_work
    index = Jobcompat::DefinedConstantIndex.new(budget: Jobcompat::Budget.new(work: 0))
    error = assert_raises(Jobcompat::Error) { index.status("ExportJob") }
    assert_equal "Analysis exceeds the work limit of 0 units.", error.message
    error = assert_raises(Jobcompat::Error) { index.locations("ExportJob") }
    assert_equal "Analysis exceeds the work limit of 0 units.", error.message
  end

  def test_fragments_carry_perform_facts_not_nodes
    analysis = Jobcompat::Analyzer.new("head", "app/job.rb", worker, index: Jobcompat::DefinedConstantIndex.new).analyze
    perform = analysis.fragments.first.performs.first
    assert_kind_of Jobcompat::Perform, perform
    assert_equal "consumer", perform.location.role
    refute_nil perform.signature
  end

  def test_engine_charges_only_the_pair_ledgers
    repo = FakeRepo.new({"app/job.rb" => worker, "app/call.rb" => "ExportJob.perform_async(1)\n"})
    budget = Jobcompat::Budget.new
    base = build(repo, label: "base", budget: budget)
    head = build(repo, label: "head", budget: budget)
    revision = [budget.count(:facts_revision), budget.count(:derived_revision)]
    pair = budget.count(:derived_pair)
    Jobcompat::Engine.new(base, head, budget: budget).evaluate
    assert_equal revision, [budget.count(:facts_revision), budget.count(:derived_revision)]
    assert_operator budget.count(:derived_pair), :>, pair
  end

  def test_worker_retained_facts_match_actual_records_and_fail_before_exceeding
    ruby_source = "class ExampleJob\n  include Sidekiq::Job\n  def perform(id); end\nend\n"
    # C1-V counterexample: 5 retained records (index, binding, fragment, include, perform).
    # Caps 0..4 must fail closed with resource_limit; cap 5 must complete with charged == 5.
    (0..4).each do |cap|
      budget = Jobcompat::Budget.new(facts_revision: cap)
      index = Jobcompat::DefinedConstantIndex.new(budget: budget)
      error = assert_raises(Jobcompat::Error) do
        Jobcompat::Analyzer.new("base", "app/example_job.rb", ruby_source, index: index, budget: budget).analyze
      end
      assert_equal "resource_limit", error.category
      assert_equal cap, budget.count(:facts_revision)
    end

    budget = Jobcompat::Budget.new(facts_revision: 5)
    index = Jobcompat::DefinedConstantIndex.new(budget: budget)
    analyzer = Jobcompat::Analyzer.new("base", "app/example_job.rb", ruby_source, index: index, budget: budget).analyze
    fragment = analyzer.fragments.fetch(0)
    retained_total = index.selected.size + analyzer.bindings.size + analyzer.fragments.size +
                     fragment.includes.size + fragment.performs.size
    assert_equal 5, retained_total
    assert_equal 5, budget.count(:facts_revision)
    assert_equal 5, budget.count(:facts_pair)

    # SnapshotBuilder adds 1 derived Contract fact (total 6 facts per revision).
    repo = FakeRepo.new({"app/example_job.rb" => ruby_source})
    error = assert_raises(Jobcompat::Error) { build(repo, label: "base", budget: Jobcompat::Budget.new(facts_revision: 5)) }
    assert_equal "resource_limit", error.category
    snapshot_budget = Jobcompat::Budget.new(facts_revision: 6)
    snapshot = build(repo, label: "base", budget: snapshot_budget)
    assert_equal ["ExampleJob"], snapshot.workers.keys
    assert_equal 6, snapshot_budget.count(:facts_revision)
  end

  def test_excerpt_utf8_expansion_and_joined_signatures_are_reserved_before_allocation
    # Non-UTF-8 source whose bytes expand under UTF-8 transcoding must reserve before slicing/encoding.
    latin1 = (+"").force_encoding(Encoding::ISO_8859_1)
    latin1 << "# encoding: ISO-8859-1\nclass ExportJob\n  include Sidekiq::Job\n  def perform(x = '"
    latin1 << ("\xE9".b.force_encoding(Encoding::ISO_8859_1) * 120)
    latin1 << "'); end\nend\n"
    measure = Jobcompat::Budget.new
    build(FakeRepo.new({"app/job.rb" => latin1}), budget: measure)
    used = measure.count(:derived_revision)
    build(FakeRepo.new({"app/job.rb" => latin1}), budget: Jobcompat::Budget.new(derived_revision: used))
    error = assert_raises(Jobcompat::Error) do
      build(FakeRepo.new({"app/job.rb" => latin1}), budget: Jobcompat::Budget.new(derived_revision: used - 1))
    end
    assert_equal "resource_limit", error.category

    # Multiple perform definitions reserve the joined signatures string before `join(" | ")`.
    multi = <<~RUBY
      class ExportJob
        include Sidekiq::Job
        def perform(#{(1..20).map { |i| "arg_#{i}" }.join(", ")}); end
        def perform(#{(1..20).map { |i| "other_#{i}" }.join(", ")}); end
      end
    RUBY
    multi_measure = Jobcompat::Budget.new
    snap = build(FakeRepo.new({"app/job.rb" => multi}), budget: multi_measure)
    assert_equal "multiple_perform_definitions", snap.workers.fetch("ExportJob").unknown_reason
    multi_used = multi_measure.count(:derived_revision)
    build(FakeRepo.new({"app/job.rb" => multi}), budget: Jobcompat::Budget.new(derived_revision: multi_used))
    error = assert_raises(Jobcompat::Error) do
      build(FakeRepo.new({"app/job.rb" => multi}), budget: Jobcompat::Budget.new(derived_revision: multi_used - 1))
    end
    assert_equal "resource_limit", error.category
  end

  def test_explain_resource_limit_never_leaks_partial_completed_output
    with_repository do |dir|
      base = commit(dir, "app/export_job.rb" => worker("id = nil"))
      commit(dir, "app/export_job.rb" => worker("id"))
      Dir.mktmpdir do |stub_dir|
        stub = File.join(stub_dir, "tight_derived_pair.rb")
        File.write(stub, <<~RUBY)
          require "jobcompat"
          orig_init = Jobcompat::Budget.instance_method(:initialize)
          Jobcompat::Budget.define_method(:initialize) do |**overrides|
            orig_init.bind_call(self, derived_pair: 3_000, **overrides)
          end
        RUBY
        out, err, status = run_cli(dir, "--base", base, "--explain", env: {"RUBYOPT" => "-r#{stub}"})
        assert_equal 2, status.exitstatus
        assert_empty out
        assert_equal "resource_limit: Analysis exceeds the pair retained-data limit of 3000 bytes.\n", err
      end
    end
  end

  def test_legacy_presence_boundary_warns_normally_and_fails_in_gate_mode
    budget = Jobcompat::DefinedConstantIndex::BUDGET
    [Entry.new("vendor/big.rb", budget + 1)].then do |entries|
      snapshot, repository = presence_fixture(entries, {"vendor/big.rb" => "x"})
      snapshot.check_presence(["ExportJob"], repository, Jobcompat::Config.defaults)
      assert_equal "unverified", snapshot.presence("ExportJob")
      snapshot, repository = presence_fixture(entries, {"vendor/big.rb" => "x"})
      error = assert_raises(Jobcompat::Error) { snapshot.check_presence(["ExportJob"], repository, Jobcompat::Config.defaults, gate: true) }
      assert_equal "resource_limit", error.category
      assert_equal "Presence verification exceeds the #{budget}-byte budget for head.", error.message
    end
    entries = [Entry.new("vendor/definition.rb", 20), Entry.new("vendor/big.rb", budget + 1)]
    snapshot, repository = presence_fixture(entries, {"vendor/definition.rb" => "class ExportJob; end\n", "vendor/big.rb" => "x"})
    [false, true].each do |gate|
      snapshot.check_presence(["ExportJob"], repository, Jobcompat::Config.defaults, gate: gate)
      assert_equal "outside_scan_scope", snapshot.presence("ExportJob")
    end
  end

  def test_retained_index_names_and_call_receivers_are_charged_before_concatenation
    joined = []
    hook = Module.new do
      define_method(:join_utf8_segments) do |segments, prefix = nil|
        result = super(segments, prefix)
        joined << result if Thread.current[:test_track_utf8_join]
        result
      end
    end
    Jobcompat::Analyzer.prepend(hook)

    cases = [
      ["module OuterDeclA\n  class InnerDeclB::WorkerDeclC\n  end\nend\n", {facts_revision: 2}, "InnerDeclB::WorkerDeclC"],
      ["module OuterWriteA\n  SimpleWriteB = 1\nend\n", {facts_revision: 2}, "OuterWriteA::SimpleWriteB"],
      ["module OuterPathA\n  PathWriteB::TargetC = 1\nend\n", {facts_revision: 2}, "PathWriteB::TargetC"],
      ["LexCallA::LexCallB::JobC.perform_async(1)\n", {facts_revision: 0}, "LexCallA::LexCallB::JobC"],
      ["BulkCallA::BulkCallB::JobC.perform_bulk([[1]])\n", {facts_revision: 0}, "BulkCallA::BulkCallB::JobC"],
      ["Sidekiq::Client.push(\"class\" => ClientConstA::JobB, \"args\" => [1])\n", {facts_revision: 0}, "ClientConstA::JobB"]
    ]

    cases.each do |source, limits, forbidden_name|
      joined.clear
      Thread.current[:test_track_utf8_join] = true
      begin
        budget = Jobcompat::Budget.new(**limits)
        index = Jobcompat::DefinedConstantIndex.new(budget: budget)
        error = assert_raises(Jobcompat::Error) do
          Jobcompat::Analyzer.new("head", "app/probe.rb", source, index: index, budget: budget).analyze
        end
        assert_equal "resource_limit", error.category
        refute_includes joined, forbidden_name
      ensure
        Thread.current[:test_track_utf8_join] = false
      end
    end

    # Also verify tight derived_revision boundary rejects BEFORE join_utf8_segments allocates the receiver/name,
    # and empty perform_bulk([]) never joins a receiver when 0 calls are emitted.
    call_src = "TightByteA::TightByteB::TightJobC.perform_async(1)\n"
    joined.clear
    Thread.current[:test_track_utf8_join] = true
    begin
      tight_b = Jobcompat::Budget.new(derived_revision: 120)
      error = assert_raises(Jobcompat::Error) do
        Jobcompat::Analyzer.new("head", "app/probe.rb", call_src, index: Jobcompat::DefinedConstantIndex.new(budget: tight_b), budget: tight_b).analyze
      end
      assert_equal "resource_limit", error.category
      assert_empty joined
    ensure
      Thread.current[:test_track_utf8_join] = false
    end

    joined.clear
    Thread.current[:test_track_utf8_join] = true
    begin
      empty_bulk = "UnusedBulkA::UnusedBulkB::JobC.perform_bulk([])\n"
      analyzed = Jobcompat::Analyzer.new("head", "app/probe.rb", empty_bulk, index: Jobcompat::DefinedConstantIndex.new).analyze
      assert_empty analyzed.calls
      assert_empty joined
    ensure
      Thread.current[:test_track_utf8_join] = false
    end

    # Client String worker name pre-charges lex, work, AST depth, and joined bytes before CanonicalWorkerName joins.
    deep_client = "Sidekiq::Client.push(\"class\" => \"#{(1..20).map { |i| "Seg#{i}" }.join('::')}\", \"args\" => [1])\n"
    error = assert_raises(Jobcompat::Error) do
      b = Jobcompat::Budget.new(ast_depth: 10)
      Jobcompat::Analyzer.new("head", "app/probe.rb", deep_client, index: Jobcompat::DefinedConstantIndex.new(budget: b), budget: b).analyze
    end
    assert_equal "resource_limit", error.category
    assert_equal "Source nesting exceeds the depth limit of 10.", error.message
  end

  def test_shared_and_distinct_call_receiver_byte_accounting
    trace_budget = Class.new(Jobcompat::Budget) do
      attr_reader :reserves

      def initialize(**limits)
        super
        @reserves = []
      end

      def reserve(bytes)
        @reserves << [caller_locations(1, 1).first.label, bytes]
        super
      end
    end

    analyze_with_trace = lambda do |source, **limits|
      budget = trace_budget.new(**limits)
      index = Jobcompat::DefinedConstantIndex.new(budget: budget)
      result = Jobcompat::Analyzer.new("head", "app/probe.rb", source, index: index, budget: budget).analyze
      emit_reserves = budget.reserves.filter_map { |label, bytes| bytes if label.end_with?("emit_call") }
      parse_reserves = budget.reserves.filter_map { |label, bytes| bytes if label.end_with?("parse") }
      [result, budget, emit_reserves, parse_reserves]
    end

    # 1. C1-V3 counterexamples across lexical_constant, client_constant, and exact_string
    #    for single arity, 2 arities, and 2 arities + unknown bulk element:
    #    the 16-byte shared receiver ("Admin::WidgetJob") is charged once while every Call charges 1 fact + 14 slots.
    {
      "lexical_single" => ['Admin::WidgetJob.perform_bulk([[1]])', [1], [nil], [16], []],
      "lexical_multi" => ['Admin::WidgetJob.perform_bulk([[1], [1, 2]])', [1, 2], [nil, nil], [16, 0], []],
      "lexical_multi_unknown" => ['Admin::WidgetJob.perform_bulk([[1], [1, 2], dyn])', [1, 2, nil], [nil, nil, "dynamic_bulk_arguments"], [16, 0, 0], []],
      "client_const_single" => ['Sidekiq::Client.push_bulk("class" => Admin::WidgetJob, "args" => [[1]])', [1], [nil], [16], []],
      "client_const_multi" => ['Sidekiq::Client.push_bulk("class" => Admin::WidgetJob, "args" => [[1], [1, 2]])', [1, 2], [nil, nil], [16, 0], []],
      "client_const_multi_unknown" => ['Sidekiq::Client.push_bulk("class" => Admin::WidgetJob, "args" => [[1], [1, 2], dyn])', [1, 2, nil], [nil, nil, "dynamic_bulk_arguments"], [16, 0, 0], []],
      "exact_string_single" => ['Sidekiq::Client.push_bulk("class" => "Admin::WidgetJob", "args" => [[1]])', [1], [nil], [0], [16]],
      "exact_string_multi" => ['Sidekiq::Client.push_bulk("class" => "Admin::WidgetJob", "args" => [[1], [1, 2]])', [1, 2], [nil, nil], [0, 0], [16]],
      "exact_string_multi_unknown" => ['Sidekiq::Client.push_bulk("class" => "Admin::WidgetJob", "args" => [[1], [1, 2], dyn])', [1, 2, nil], [nil, nil, "dynamic_bulk_arguments"], [0, 0, 0], [16]]
    }.each do |case_name, (src, expected_arities, expected_reasons, expected_emit, expected_parse)|
      result, budget, emit_reserves, parse_reserves = analyze_with_trace.call(src)
      calls = result.calls
      assert_equal expected_arities, calls.map(&:arity), case_name
      assert_equal expected_reasons, calls.map(&:unknown_reason), case_name
      assert_equal Array.new(calls.length, "Admin::WidgetJob"), calls.map(&:receiver), case_name
      calls.drop(1).each { |call| assert_same calls.first.receiver, call.receiver, case_name }
      assert_equal expected_emit, emit_reserves, case_name
      assert_equal expected_parse, parse_reserves, case_name
      assert_equal calls.length, budget.count(:facts_revision), case_name
      assert_equal calls.length, budget.count(:facts_pair), case_name
    end

    # 2. Distinct receivers and independently allocated equal-value receivers across separate statements
    #    do NOT share String identity and each charges its own receiver string bytes (no global interning).
    distinct_res, distinct_b, distinct_emit, = analyze_with_trace.call("Admin::AlphaJob.perform_async(1)\nAdmin::BravoJob.perform_async(1)\n")
    assert_equal %w[Admin::AlphaJob Admin::BravoJob], distinct_res.calls.map(&:receiver)
    assert_equal [15, 15], distinct_emit
    assert_equal 2, distinct_b.count(:facts_revision)

    equal_res, equal_b, equal_emit, = analyze_with_trace.call("Admin::WidgetJob.perform_async(1)\nAdmin::WidgetJob.perform_async(1, 2)\n")
    assert_equal %w[Admin::WidgetJob Admin::WidgetJob], equal_res.calls.map(&:receiver)
    refute_same equal_res.calls[0].receiver, equal_res.calls[1].receiver
    assert_equal [16, 16], equal_emit
    assert_equal 2, equal_b.count(:facts_revision)

    # 3. Independently calculated first-principles byte and fact accounting (not derived from budget.count):
    #    For each 45-byte call node `Admin::WidgetJob.perform_bulk(...)` with 0 declarations/literals:
    #    - Per Call: 14 slots * 8 B (112 B) + (48 + 45) B Location (93 B) + 2 normalized token lists
    #      (`2 * (token_count * 16 + token_char_bytes)`), 1 fact.
    #    - Shared receiver `"Admin::WidgetJob"`: +16 B ONCE across the entire bulk statement (+0 B on reuse):
    #      * 1 arity  (12 tokens, 36 token B): 1 * (112 + 93 + 2 * (12 * 16 + 36)) + 16 = 677 B, 1 fact.
    #      * 2 arities (18 tokens, 42 token B): 2 * (112 + 93 + 2 * (18 * 16 + 42)) + 16 = 1,746 B, 2 facts.
    #      * 3 arities (21 tokens, 45 token B): 3 * (112 + 93 + 2 * (21 * 16 + 45)) + 16 = 2,917 B, 3 facts.
    one_arity_45b   = "Admin::WidgetJob.perform_bulk([[1]]         )"
    two_arity_45b   = "Admin::WidgetJob.perform_bulk([[1], [1, 2]] )"
    three_arity_45b = "Admin::WidgetJob.perform_bulk([[],[1],[1,2]])"
    assert_equal [45, 45, 45], [one_arity_45b, two_arity_45b, three_arity_45b].map(&:bytesize)

    [[one_arity_45b, 677, 1], [two_arity_45b, 1_746, 2], [three_arity_45b, 2_917, 3]].each do |src, expected_bytes, expected_facts|
      res, measured, = analyze_with_trace.call(src)
      assert_equal expected_facts, res.calls.length
      assert_equal expected_facts, measured.count(:facts_revision)
      assert_equal expected_facts, measured.count(:facts_pair)
      assert_equal expected_bytes, measured.count(:derived_revision)
      assert_equal expected_bytes, measured.count(:derived_pair)

      # Exact derived_revision budget passes; exact - 1 fails with resource_limit.
      exact_res, = analyze_with_trace.call(src, derived_revision: expected_bytes, facts_revision: expected_facts)
      assert_equal expected_facts, exact_res.calls.length
      err_bytes = assert_raises(Jobcompat::Error) { analyze_with_trace.call(src, derived_revision: expected_bytes - 1) }
      assert_equal "resource_limit", err_bytes.category
      err_facts = assert_raises(Jobcompat::Error) { analyze_with_trace.call(src, facts_revision: expected_facts - 1) }
      assert_equal "resource_limit", err_facts.category
    end

    # Standalone CanonicalWorkerName compatibility (budget: nil default) remains unchanged.
    assert_equal "Admin::WidgetJob", Jobcompat::CanonicalWorkerName.parse("Admin::WidgetJob")
  end

  # Every measuring (`inspect_bytes`) and rendering (`inspect`) visit to one
  # nested element, seen from outside the code under test.
  def structural_visits
    visits = []
    trace = TracePoint.new(:call, :c_call) do |event|
      case event.method_id
      when :inspect_bytes then visits << :measure if event.event == :call
      when :inspect then visits << :render if event.event == :c_call
      end
    end
    trace.enable { yield }
    visits
  end

  def node_count(value)
    1 + (value.is_a?(Array) ? value.sum { |item| node_count(item) } : 0)
  end

  def analyze_unsupported(includes, **limits)
    source = "module Admin; class Jobs::MailJob; #{includes}; end; end\n"
    budget = Jobcompat::Budget.new(**limits)
    index = Jobcompat::DefinedConstantIndex.new(budget: budget)
    result = nil
    visits = structural_visits do
      result = Jobcompat::Analyzer.new("head", "app/mail_job.rb", source, index: index, budget: budget).analyze
    rescue Jobcompat::Error => error
      result = error
    end
    [result, visits, budget]
  end

  def build_source(source, **limits)
    budget = Jobcompat::Budget.new(**limits)
    result = nil
    visits = structural_visits do
      result = build(FakeRepo.new({"app/job.rb" => source}), budget: budget)
    rescue Jobcompat::Error => error
      result = error
    end
    [result, visits, budget]
  end

  def assert_work_limit(result, limit)
    assert_instance_of Jobcompat::Error, result
    assert_equal ["resource_limit", "Analysis exceeds the work limit of #{limit} units."], [result.category, result.message]
  end

  def test_one_include_fingerprint_needs_no_sort_key
    used = ["include Sidekiq::Job", "include Sidekiq::Job, Auditable", "include Sidekiq::Job, #{(1..40).map { |i| "A#{i}" }.join(", ")}"].map do |includes|
      result, visits, budget = analyze_unsupported(includes)
      tokens = result.unknowns.fetch(0).fingerprint_parts.last
      assert_equal 1, tokens.length
      assert_empty visits
      # AST visits and the one list element; nothing depends on the tokens.
      budget.count(:work) - budget.count(:walk_visits)
    end
    assert_equal [1, 1, 1], used
  end

  def test_include_fingerprint_order_is_admitted_as_common_work
    [["include Sidekiq::Worker; include Sidekiq::Job", 2],
     ["include Sidekiq::Worker, Auditable; include Sidekiq::Job", 2],
     ["include Sidekiq::Worker, #{(1..40).map { |i| "A#{i}" }.join(", ")}; include Sidekiq::Job", 2]].each do |includes, count|
      result, visits, budget = analyze_unsupported(includes)
      tokens = result.unknowns.fetch(0).fingerprint_parts.last
      assert_equal tokens.sort_by(&:inspect), tokens
      nodes = tokens.sum { |item| node_count(item) }
      # Each element is measured once and rendered once, all measuring first;
      # two items need one comparison.
      assert_equal [:measure] * nodes + [:render] * nodes, visits
      total = budget.count(:work)
      assert_equal budget.count(:walk_visits) + count + 2 * nodes + 1, total
      assert_equal 0, budget.count(:alias_work)
      assert_equal 6, budget.count(:facts_revision)

      exact, = analyze_unsupported(includes, work: total)
      assert_equal result.unknowns, exact.unknowns
      short, = analyze_unsupported(includes, work: total - 1)
      assert_work_limit short, total - 1
      bytes = budget.count(:derived_revision)
      assert_equal result.unknowns, analyze_unsupported(includes, derived_revision: bytes).first.unknowns
      assert_equal "resource_limit", analyze_unsupported(includes, derived_revision: bytes - 1).first.category
    end
  end

  def test_include_fingerprints_are_not_entered_before_their_work_is_admitted
    includes = "include Sidekiq::Worker, Auditable; include Sidekiq::Job"
    result, visits, = analyze_unsupported(includes)
    nodes = result.unknowns.fetch(0).fingerprint_parts.last.sum { |item| node_count(item) }
    assert_equal 2 * nodes, visits.length
    started = (0..).find { |limit| analyze_unsupported(includes, work: limit)[1].any? }
    # The first two units admit the first root: one visit now, one rendering later.
    (0...started).each { |limit| assert_empty analyze_unsupported(includes, work: limit)[1] }
    (0...2 * nodes).each do |extra|
      error, seen, = analyze_unsupported(includes, work: started + extra)
      assert_work_limit error, started + extra
      admitted = extra + 2
      assert_operator seen.count(:measure) * 2, :<=, admitted
      assert_empty seen.select { |visit| visit == :render } if admitted < 2 * nodes
    end
  end

  PERFORM = "include Sidekiq::Job; def perform(%s); end"

  def test_one_contract_fingerprint_needs_no_sort_key
    outer = ["id", "id, locale = :en", (1..60).map { |i| "a#{i}" }.join(", ")].map do |signature|
      snapshot, visits, budget = build_source("class MailJob; #{format(PERFORM, signature)}; end\n")
      assert_equal [1, 1, 1], snapshot.workers.fetch("MailJob").fingerprint_parts.map(&:length)
      assert_empty visits
      budget.count(:work) - budget.count(:walk_visits)
    end
    assert_equal 1, outer.uniq.length
  end

  def contract_sources
    {
      performs: "class MailJob; #{format(PERFORM, "id")}; def perform(id, locale = :en); end; end\n",
      wide_performs: "class MailJob; #{format(PERFORM, "id")}; def perform(#{(1..60).map { |i| "a#{i}" }.join(", ")}); end; end\n",
      scopes: "class MailJob; #{format(PERFORM, "id")}; end\nclass MailJob; include Sidekiq::Worker; end\n",
      nested_scopes: "#{(1..12).map { |i| "module M#{i}; " }.join}class MailJob; #{format(PERFORM, "a")}; def perform(b, c); end; end; class MailJob; include Sidekiq::Worker; end#{"; end" * 12}\n"
    }
  end

  # Work that does not depend on what the fingerprints hold: the fragment
  # grouping, the contract's own lists and their ordering, and the resolver's
  # first binding scan.
  def contract_outer_work(snapshot, source)
    contract = snapshot.workers.values.fetch(0)
    lists = contract.fingerprint_parts
    source.scan("class MailJob").length + 1 +
      lists[0].length + source.scan("include ").length + lists[1].length + 2 * lists[2].length + 1 +
      location_sort_work(contract) + signature_sort_work(source) + resolver_scan_work(snapshot)
  end

  # The comparisons Ruby makes to order `list`, counted without the code under
  # test, so the expected work follows the sort of the running Ruby.
  def comparisons(list)
    count = 0
    list.sort do |left, right|
      count += 1
      left <=> right
    end
    count
  end

  def location_key(location) = [location.path, location.line, location.column, location.role]

  # In one file the declarations, includes, and performs are each found in
  # source order and joined in that order.
  def location_sort_work(contract)
    declarations = contract.declaration_locations
    performs, others = contract.locations.partition { |location| location.role == "consumer" }
    [declarations, performs, declarations + (others - declarations) + performs].sum { |list| comparisons(list.map { |item| location_key(item) }) }
  end

  def signature_sort_work(source) = comparisons(source.scan(/def (perform\(.*?\))/).flatten)

  def resolver_scan_work(snapshot)
    snapshot.bindings.values.sum(&:length) + snapshot.bindings.length
  end

  def test_contract_fingerprint_order_is_admitted_as_common_work
    single_source = "class MailJob; #{format(PERFORM, "id")}; end\n"
    single, _, single_budget = build_source(single_source)
    # Configuration globs cost the same for the one file of every fixture.
    globs = single_budget.count(:work) - single_budget.count(:walk_visits) - contract_outer_work(single, single_source)
    contract_sources.each do |label, source|
      snapshot, visits, budget = build_source(source)
      contract = snapshot.workers.values.fetch(0)
      ordered = contract.fingerprint_parts.select { |list| list.length > 1 }
      refute_empty ordered, label
      contract.fingerprint_parts.each { |list| assert_equal list.sort_by(&:inspect), list }
      nodes = ordered.map { |list| list.sum { |item| node_count(item) } }
      assert_equal nodes.flat_map { |count| [:measure] * count + [:render] * count }, visits, label
      # Every ordered list holds two items and needs one comparison.
      assert_equal [2], ordered.map(&:length).uniq
      total = budget.count(:work)
      expected = globs + budget.count(:walk_visits) + contract_outer_work(snapshot, source) + 2 * nodes.sum + ordered.length
      assert_equal expected, total, label

      exact, = build_source(source, work: total)
      assert_equal snapshot.workers, exact.workers
      short, = build_source(source, work: total - 1)
      assert_work_limit short, total - 1
      facts = budget.count(:facts_revision)
      assert_equal snapshot.workers, build_source(source, facts_revision: facts).first.workers
      assert_equal "resource_limit", build_source(source, facts_revision: facts - 1).first.category
    end
  end

  def test_contract_fingerprints_are_not_entered_before_their_work_is_admitted
    source = contract_sources.fetch(:performs)
    snapshot, _, budget = build_source(source)
    nodes = snapshot.workers.fetch("MailJob").fingerprint_parts.last.sum { |item| node_count(item) }
    # The signature order and the resolver's first binding scan follow.
    before = budget.count(:work) - resolver_scan_work(snapshot) - signature_sort_work(source) - 2 * nodes - 1
    (0..2 * nodes).each do |extra|
      error, seen, = build_source(source, work: before + extra)
      assert_work_limit error, before + extra
      assert_operator seen.count(:measure) * 2, :<=, extra
      assert_empty seen.select { |visit| visit == :render } if extra < 2 * nodes
    end
    # The contract fact is admitted before any fingerprint is entered.
    facts = budget.count(:facts_revision)
    error, seen, = build_source(source, facts_revision: facts - 1)
    assert_equal "resource_limit", error.category
    assert_empty seen
  end

  def test_fingerprint_order_is_exact_for_any_width_and_depth
    deep = 40.times.reduce(["leaf"]) { |inner, _| [inner] }
    [[["b"], ["a"]], [["b", (1..200).map(&:to_s)], ["a"]], [["b", deep], ["a", [:x, nil]]]].each do |parts|
      nodes = parts.sum { |item| node_count(item) }
      work = 2 * nodes + 1
      budget = Jobcompat::Budget.new
      ordered = Jobcompat::FingerprintOrder.call(parts, budget)
      assert_equal parts.reverse.map(&:object_id), ordered.map(&:object_id)
      assert_equal work, budget.count(:work)
      bytes = 8 * 4 * 2 + parts.sum { |item| Jobcompat::Budget.inspect_bytes(item) }
      assert_equal [bytes, bytes], [budget.count(:derived_revision), budget.count(:derived_pair)]
      Jobcompat::FingerprintOrder.call(parts, Jobcompat::Budget.new(work: work, derived_revision: bytes, derived_pair: bytes))
      [{work: work - 1}, {derived_revision: bytes - 1}, {derived_pair: bytes - 1}].each do |limit|
        assert_raises(Jobcompat::Error) { Jobcompat::FingerprintOrder.call(parts, Jobcompat::Budget.new(**limit)) }
      end
      seen = structural_visits do
        assert_raises(Jobcompat::Error) { Jobcompat::FingerprintOrder.call(parts, Jobcompat::Budget.new(work: 0)) }
        assert_raises(Jobcompat::Error) { Jobcompat::FingerprintOrder.call(parts, Jobcompat::Budget.new(derived_revision: 0)) }
      end
      assert_empty seen
      # Without room for the last key, no key is rendered.
      seen = structural_visits { assert_raises(Jobcompat::Error) { Jobcompat::FingerprintOrder.call(parts, Jobcompat::Budget.new(derived_pair: bytes - 1)) } }
      assert_equal [:measure], seen.uniq
    end
    closed = Jobcompat::Budget.new(work: 0, derived_revision: 0)
    [[], [["only", deep]]].each { |parts| assert_equal parts, Jobcompat::FingerprintOrder.call(parts, closed) }
  end

  SortCall = Struct.new(:input, :work_before, :alias_before, :bytes_before, :charged, :alias_charged, :comparisons)

  # Every ordering SnapshotBuilder makes, seen from outside: the list it is
  # given, the common work it consumes, and the comparisons that really run. A
  # location comparison counts once, whichever fields it reads.
  def build_sorts(sources, **limits)
    budget = Jobcompat::Budget.new(**limits)
    calls = []
    active = nil
    comparing = false
    trace = TracePoint.new(:call, :return, :c_call) do |event|
      case [event.event, event.method_id]
      when [:call, :sort_in_place]
        active = SortCall.new(event.binding.local_variable_get(:list).dup, budget.count(:work), budget.count(:alias_work), budget.count(:derived_revision), 0, 0, 0)
        calls << active
      when [:return, :sort_in_place]
        active.charged = budget.count(:work) - active.work_before
        active.alias_charged = budget.count(:alias_work) - active.alias_before
        active = nil
      when [:call, :compare_locations]
        active.comparisons += 1
        comparing = true
      when [:return, :compare_locations] then comparing = false
      when [:c_call, :<=>] then active.comparisons += 1 if active && !comparing
      end
    end
    result = trace.enable do
      build(SourceSnapshot::SourceRepository.new(sources), budget: budget)
    rescue Jobcompat::Error => error
      error
    end
    [result, calls, budget]
  end

  def sort_key(item)
    case item
    when String then item
    when Jobcompat::Perform then location_key(item.location)
    else location_key(item)
    end
  end

  NAMES = %w[Delta Alpha Kilo Echo Bravo Lima Golf Charlie India Foxtrot Hotel Juliet].freeze

  def worker_sources(names)
    names.each_with_index.to_h { |name, index| [format("app/f%02d.rb", index), "class #{name}Job; #{format(PERFORM, "id")}; end\n"] }
  end

  # The order of the files is the order the fragments are found in.
  def reopened_sources(names)
    names.to_h { |name| ["app/#{name.downcase}.rb", "class MailJob; #{format(PERFORM, name.downcase)}; end\n"] }
  end

  def sort_fixtures
    shared = (1..9).map { |index| "#{"Shared" * 20}#{10 - index}" }
    {
      names_mixed: worker_sources(NAMES), names_ordered: worker_sources(NAMES.sort), names_reversed: worker_sources(NAMES.sort.reverse),
      names_shared_prefix: worker_sources(shared), names_pair: worker_sources(%w[Beta Alpha]),
      reopened_mixed: reopened_sources(NAMES), reopened_ordered: reopened_sources(NAMES.sort), reopened_reversed: reopened_sources(NAMES.sort.reverse),
      one_line: {"app/a.rb" => "class MailJob; #{format(PERFORM, "b")}; def perform(a); end; end; class MailJob; include Sidekiq::Worker; end\n"},
      equal_signatures: {"app/b.rb" => "class MailJob; #{format(PERFORM, "id")}; end\n", "app/a.rb" => "class MailJob\n#{format(PERFORM, "id")}\nend\n"}
    }
  end

  def test_snapshot_orderings_charge_each_comparison_once
    sort_fixtures.each do |label, sources|
      snapshot, calls, budget = build_sorts(sources)
      assert_kind_of Jobcompat::RevisionSnapshot, snapshot, label
      calls.each do |call|
        needed = comparisons(call.input.map { |item| sort_key(item) })
        assert_equal [needed, needed, 0], [call.charged, call.comparisons, call.alias_charged], label
      end
      assert_operator calls.sum(&:charged), :>, 0

      total = budget.count(:work)
      assert_equal snapshot.workers, build_sorts(sources, work: total).first.workers
      assert_work_limit build_sorts(sources, work: total - 1).first, total - 1
      bytes = budget.count(:derived_revision)
      assert_equal snapshot.workers, build_sorts(sources, derived_revision: bytes).first.workers
      assert_equal "resource_limit", build_sorts(sources, derived_revision: bytes - 1).first.category
    end
  end

  def test_snapshot_ordering_inputs_are_the_expected_lists
    _, calls, = build_sorts(worker_sources(NAMES))
    # The names, then three location lists for each single-perform worker.
    assert_equal NAMES.map { |name| "#{name}Job" }, calls.fetch(0).input
    assert_equal [1, 1, 3] * NAMES.length, calls.drop(1).map { |call| call.input.length }

    _, calls, = build_sorts(reopened_sources(NAMES))
    paths = NAMES.map { |name| "app/#{name.downcase}.rb" }
    assert_equal [1, 12, 12, 36, 12], calls.map { |call| call.input.length }
    assert_equal paths, calls[1].input.map(&:path)
    assert_equal paths, calls[2].input.map { |perform| perform.location.path }
    # Ordered declarations, the includes as found, and ordered performs.
    assert_equal paths.sort + paths + paths.sort, calls[3].input.map(&:path)
    assert_equal NAMES.sort.map { |name| "perform(#{name.downcase})" }, calls[4].input
  end

  def test_snapshot_orderings_stop_before_the_first_unadmitted_comparison
    sort_fixtures.each do |label, sources|
      _, full, = build_sorts(sources)
      full.each_with_index do |call, index|
        next if call.charged.zero?

        [0, call.charged - 1].uniq.each do |room|
          error, seen, = build_sorts(sources, work: call.work_before + room)
          assert_work_limit error, call.work_before + room
          assert_equal [index + 1, room], [seen.length, seen.last.comparisons], label
        end
        _, seen, = build_sorts(sources, work: call.work_before + call.charged)
        assert_equal call.charged, seen.fetch(index).comparisons, label
      end
    end
    error, seen, = build_sorts(worker_sources(NAMES), work: 0)
    assert_work_limit error, 0
    assert_empty seen
  end

  def test_empty_and_single_lists_need_no_comparison
    assert_equal [[]], build_sorts({"app/a.rb" => "# none\n"})[1].map(&:input)
    _, calls, = build_sorts({"app/a.rb" => "class MailJob; include Sidekiq::Job; end\n"})
    # Name, declaration, performs, locations, and signatures.
    assert_equal [1, 1, 0, 2, 0], calls.map { |call| call.input.length }
    assert_equal [0, 0, 0, 1, 0], calls.map(&:charged)
  end

  def test_ordered_name_and_signature_lists_are_admitted_before_they_exist
    sources = reopened_sources(NAMES)
    _, calls, = build_sorts(sources)
    [calls.first, calls.last].each do |call|
      index = calls.index(call)
      assert_equal index + 1, build_sorts(sources, derived_revision: call.bytes_before)[1].length
      error, seen, = build_sorts(sources, derived_revision: call.bytes_before - 1)
      assert_equal "resource_limit", error.category
      assert_equal index, seen.length
    end
  end

  def test_snapshot_orderings_keep_their_order
    [NAMES, NAMES.sort, NAMES.sort.reverse].each do |names|
      assert_equal NAMES.sort.map { |name| "#{name}Job" }, build_sorts(worker_sources(names)).first.workers.keys
      contract = build_sorts(reopened_sources(names)).first.workers.fetch("MailJob")
      paths = NAMES.sort.map { |name| "app/#{name.downcase}.rb" }
      assert_equal paths, contract.declaration_locations.map(&:path)
      assert_equal paths.flat_map { |path| [path] * 3 }, contract.locations.map(&:path)
      assert_equal contract.locations.map { |item| location_key(item) }.sort, contract.locations.map { |item| location_key(item) }
      assert_equal NAMES.sort.map { |name| "perform(#{name.downcase})" }.join(" | "), contract.signature
    end
  end

  def test_location_comparison_equals_the_composite_key_order
    builder = Jobcompat::SnapshotBuilder.new(nil, nil)
    locations = %w[a b].product([1, 2], [1, 2], %w[consumer worker_declaration]).map { |path, line, column, role| Jobcompat::Location.new("head", path, line, column, role, nil) }
    locations.product(locations) do |left, right|
      assert_equal location_key(left) <=> location_key(right), builder.send(:compare_locations, left, right)
    end
  end
end
