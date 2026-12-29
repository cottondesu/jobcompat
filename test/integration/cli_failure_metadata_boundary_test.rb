# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "stringio"
require_relative "../../lib/jobcompat"

# Thread-local injection for failure-report boundary tests: an optional reduced output
# budget for Formatter renders, a failure point, a long configuration display path,
# a render counter and an optional fault raised inside the first failure render.
module FailureMetadataInjection
  THREAD_KEY = :jobcompat_failure_metadata_injection
  Path = Struct.new(:display_path)

  class << self
    def state
      Thread.current[THREAD_KEY] || {}
    end

    def with(**options)
      previous = Thread.current[THREAD_KEY]
      Thread.current[THREAD_KEY] = options
      yield
    ensure
      Thread.current[THREAD_KEY] = previous
    end

    def diagnostics
      (1..state.fetch(:count, 12)).map do |line|
        {
          category: "parse_error",
          message: "app/sample.rb:#{line}: expected an expression",
          location: {revision: "head", path: "app/sample.rb", line: line, column: 1, role: "syntax_error"}
        }
      end
    end
  end
end

module CappedFailureMetadataOutput
  def json(envelope, budget: Jobcompat::Budget.new)
    observe_render
    super(envelope, budget: metadata_capped(budget))
  end

  def text(envelope, explanations: nil, policy: nil, budget: Jobcompat::Budget.new)
    observe_render
    super(envelope, explanations: explanations, policy: policy, budget: metadata_capped(budget))
  end

  private

  def observe_render
    state = FailureMetadataInjection.state
    state[:renders] << :render if state[:renders]
    fault = state[:fault]
    return unless fault

    Thread.current[FailureMetadataInjection::THREAD_KEY] = state.merge(fault: nil)
    case fault
    when :internal
      raise Jobcompat::Error.internal("injected internal error")
    when :argument
      raise ArgumentError, "injected argument error"
    end
  end

  def metadata_capped(budget)
    state = FailureMetadataInjection.state
    limits = {}
    limits[:output_bytes] = state[:cap] if state[:cap]
    limits[:output_entries] = state[:entries] if state[:entries]
    limits.empty? ? budget : Jobcompat::Budget.new(**limits)
  end
end
Jobcompat::Formatter.singleton_class.prepend(CappedFailureMetadataOutput)

module InjectedMetadataGitFailure
  BASE_SHA = "1" * 40
  HEAD_SHA = "2" * 40

  # Stands in for the repository so that these tests never depend on real Git state.
  class FakeRepository
    def resolve(reference, label)
      if FailureMetadataInjection.state[:point] == :head && label.to_s == "head"
        raise Jobcompat::Error.syntax(FailureMetadataInjection.diagnostics, [])
      end
      label.to_s == "head" ? HEAD_SHA : BASE_SHA
    end
  end

  def new(*arguments, **keywords)
    point = FailureMetadataInjection.state[:point]
    raise Jobcompat::Error.syntax(FailureMetadataInjection.diagnostics, []) if point == :git
    return FakeRepository.new if point
    super
  end
end
Jobcompat::GitRepository.singleton_class.prepend(InjectedMetadataGitFailure)

module InjectedMetadataConfig
  def load(*arguments, **keywords)
    state = FailureMetadataInjection.state
    raise Jobcompat::Error.syntax(FailureMetadataInjection.diagnostics, []) if state[:point] == :config
    return FailureMetadataInjection::Path.new(state[:config_path]) if state[:config_path]

    super
  end
end
Jobcompat::Config.singleton_class.prepend(InjectedMetadataConfig)

module InjectedMetadataSnapshotFailure
  def initialize(*arguments, **keywords)
    if FailureMetadataInjection.state[:point] == :snapshot
      raise Jobcompat::Error.syntax(FailureMetadataInjection.diagnostics, [])
    end
    super
  end
end
Jobcompat::SnapshotBuilder.prepend(InjectedMetadataSnapshotFailure)

class CliFailureMetadataBoundaryTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  LIB = File.join(ROOT, "lib")
  OMITTED = "[reference omitted: output limit]"
  LONG = "a" * 9_000_000
  ESCAPED = "\u0001"

  SUBPROCESS = <<~'RUBY'
    require "jobcompat"
    format = ARGV[0]
    CAP = ARGV[1] == "none" ? nil : Integer(ARGV[1], 10)
    LONG = "a" * 9_000_000
    DIAGNOSTICS = (1..12).map do |line|
      {category: "parse_error", message: "app/sample.rb:#{line}: expected an expression",
       location: {revision: "head", path: "app/sample.rb", line: line, column: 1, role: "syntax_error"}}
    end
    module Cap
      def json(envelope, budget: Jobcompat::Budget.new)
        super(envelope, budget: CAP ? Jobcompat::Budget.new(output_bytes: CAP) : budget)
      end

      def text(envelope, explanations: nil, policy: nil, budget: Jobcompat::Budget.new)
        super(envelope, explanations: explanations, policy: policy, budget: CAP ? Jobcompat::Budget.new(output_bytes: CAP) : budget)
      end
    end
    Jobcompat::Formatter.singleton_class.prepend(Cap)
    module GitFailure
      def new(*arguments, **keywords)
        raise Jobcompat::Error.syntax(DIAGNOSTICS, [])
      end
    end
    Jobcompat::GitRepository.singleton_class.prepend(GitFailure)
    exit Jobcompat::CLI.start(["check", "--base", LONG, "--head", LONG, "--format", format], stdout: $stdout, stderr: $stderr)
  RUBY

  def test_json_fallback_omits_long_references_at_the_default_budget
    code, stdout, stderr, renders = invoke("json", point: :git, base: LONG, head: LONG)

    assert_equal 2, code
    assert_equal "", stderr
    envelope = JSON.parse(stdout)
    assert_equal 3, envelope.fetch("schema_version")
    assert_equal "failed", envelope.fetch("status")
    assert_equal OMITTED, envelope.dig("comparison", "base", "ref")
    assert_equal OMITTED, envelope.dig("comparison", "head", "ref")
    assert_nil envelope.dig("comparison", "base", "sha")
    assert_nil envelope.dig("comparison", "head", "sha")
    assert_equal ["resource_limit"], categories(envelope)
    assert_operator stdout.bytesize, :<, 8_000
    assert_equal 2, renders
  end

  def test_json_fallback_preserves_resolved_sha_and_omits_other_long_references
    code, stdout, stderr, renders = invoke("json", point: :head, head: LONG, config_path: LONG)

    assert_equal 2, code
    assert_equal "", stderr
    envelope = JSON.parse(stdout)
    assert_equal "HEAD", envelope.dig("comparison", "base", "ref")
    assert_match(/\A[0-9a-f]{40}\z/, envelope.dig("comparison", "base", "sha"))
    assert_equal OMITTED, envelope.dig("comparison", "head", "ref")
    assert_nil envelope.dig("comparison", "head", "sha")
    assert_equal OMITTED, envelope.dig("configuration", "path")
    assert_equal ["resource_limit"], categories(envelope)
    assert_operator stdout.bytesize, :<, 8_000
    assert_equal 2, renders
  end

  def test_json_fallback_keeps_both_resolved_shas
    _, nominal, = invoke("json", point: :snapshot, config_path: LONG)
    code, stdout, = invoke("json", point: :snapshot, config_path: LONG, cap: nominal.bytesize - 1)

    assert_equal 2, code
    envelope = JSON.parse(stdout)
    assert_match(/\A[0-9a-f]{40}\z/, envelope.dig("comparison", "base", "sha"))
    assert_match(/\A[0-9a-f]{40}\z/, envelope.dig("comparison", "head", "sha"))
    assert_equal OMITTED, envelope.dig("configuration", "path")
    assert_equal ["resource_limit"], categories(envelope)
  end

  def test_json_normal_report_keeps_long_references_verbatim
    code, stdout, stderr, renders = invoke("json", point: :head, head: "h" * 300, config_path: "c" * 300)

    assert_equal 2, code
    assert_equal "", stderr
    envelope = JSON.parse(stdout)
    assert_equal "h" * 300, envelope.dig("comparison", "head", "ref")
    assert_equal "c" * 300, envelope.dig("configuration", "path")
    refute_includes categories(envelope), "resource_limit"
    assert_equal 1, renders
  end

  {256 => "h" * 256, 257 => OMITTED}.each do |size, expected|
    define_method("test_json_fallback_reference_limit_at_#{size}_bytes") do
      value = "h" * size
      _, nominal, = invoke("json", point: :head, head: value, config_path: "c")
      code, stdout, stderr, renders = invoke("json", point: :head, head: value, config_path: "c", cap: nominal.bytesize - 1)

      assert_equal 2, code
      assert_equal "", stderr
      envelope = JSON.parse(stdout)
      assert_equal expected, envelope.dig("comparison", "head", "ref")
      assert_equal "c", envelope.dig("configuration", "path")
      assert_equal ["resource_limit"], categories(envelope)
      assert_equal 2, renders
    end
  end

  def test_json_fallback_bounds_json_escape_amplification
    ["\"" * 300, "#{ESCAPED}" * 300].each do |value|
      _, nominal, = invoke("json", point: :head, head: value, config_path: "c")
      code, stdout, = invoke("json", point: :head, head: value, config_path: "c", cap: nominal.bytesize - 1)

      assert_equal 2, code
      assert_equal OMITTED, JSON.parse(stdout).dig("comparison", "head", "ref")
    end
    kept = ESCAPED * 256
    _, nominal, = invoke("json", point: :head, head: kept, config_path: "c")
    code, stdout, = invoke("json", point: :head, head: kept, config_path: "c", cap: nominal.bytesize - 1)

    assert_equal 2, code
    assert_equal kept, JSON.parse(stdout).dig("comparison", "head", "ref")
    assert_operator stdout.bytesize, :<, 8_000
  end

  def test_json_fallback_omits_only_the_long_reference
    code, stdout, = invoke("json", point: :git, base: LONG, head: "release", cap: 700)

    assert_equal 2, code
    envelope = JSON.parse(stdout)
    assert_equal OMITTED, envelope.dig("comparison", "base", "ref")
    assert_equal "release", envelope.dig("comparison", "head", "ref")
  end

  def test_json_fallback_size_is_independent_of_the_original_diagnostics
    _, twelve, = invoke("json", point: :config, cap: 700, count: 12)
    _, thousand, = invoke("json", point: :config, cap: 700, count: 1_000)

    assert_equal twelve, thousand
    assert_includes twelve, "resource_limit"
  end

  def test_tiny_test_budget_ends_with_exit_two_and_no_output
    %w[text json].each do |format|
      code, stdout, stderr, renders = invoke(format, point: :config, cap: 1)

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal "", stderr
      assert_equal 2, renders
    end
  end

  def test_entries_budget_boundaries
    normal = smallest_limit(:entries, "json", point: :config) { |code, stdout,| code == 2 && stdout.include?("expected an expression") }
    code, stdout, = invoke("json", point: :config, entries: normal - 1)

    assert_equal 2, code
    assert_equal ["resource_limit"], categories(JSON.parse(stdout))

    fallback = smallest_limit(:entries, "json", point: :config) { |code, stdout,| code == 2 && !stdout.empty? }
    code, stdout, stderr, = invoke("json", point: :config, entries: fallback - 1)

    assert_equal 2, code
    assert_equal "", stdout
    assert_equal "", stderr
  end

  def test_non_budget_errors_inside_the_failure_render_are_not_converted
    error = assert_raises(Jobcompat::Error) { invoke("json", point: :config, fault: :internal) }
    assert_equal "internal_error", error.category
    assert_raises(ArgumentError) { invoke("json", point: :config, fault: :argument) }
  end

  def test_text_failure_with_long_references_is_unchanged
    code, stdout, stderr, renders = invoke("text", point: :git, base: LONG, head: LONG)

    assert_equal 2, code
    assert_equal "", stdout
    assert_match(/\Aparse_error:/, stderr)
    refute_includes stderr, "resource_limit"
    assert_equal 1, renders
  end

  def test_cli_process_exit_status_with_long_references
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", SUBPROCESS, "json", "none", chdir: ROOT)
    assert_equal 2, status.exitstatus
    assert_equal "", err
    assert_equal OMITTED, JSON.parse(out).dig("comparison", "base", "ref")

    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", SUBPROCESS, "json", "1", chdir: ROOT)
    assert_equal 2, status.exitstatus
    assert_equal "", out
    assert_equal "", err
  end

  private

  def invoke(format, point: :config, base: "HEAD", head: "HEAD", config_path: nil, count: 12, cap: nil, entries: nil, fault: nil)
    stdout = StringIO.new
    stderr = StringIO.new
    renders = []
    code = FailureMetadataInjection.with(point: point, config_path: config_path, count: count, cap: cap, entries: entries,
      fault: fault, renders: renders) do
      Jobcompat::CLI.start(["check", "--base", base, "--head", head, "--format", format], stdout: stdout, stderr: stderr)
    end
    [code, stdout.string, stderr.string, renders.size]
  end

  def smallest_limit(kind, format, **options)
    low = 0
    high = 1
    high *= 2 until yield(invoke(format, **options.merge(kind => high)))
    while high - low > 1
      middle = (low + high) / 2
      if yield(invoke(format, **options.merge(kind => middle)))
        high = middle
      else
        low = middle
      end
    end
    high
  end

  def categories(envelope)
    envelope.fetch("diagnostics").map { |diagnostic| diagnostic.fetch("category") }
  end
end
