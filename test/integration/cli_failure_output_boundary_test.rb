# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "stringio"
require_relative "../../lib/jobcompat"

# C2-R1: the CLI failure report must stay bounded when the report itself exceeds the
# output budget. The budget is reduced only inside each test; production limits are
# unchanged. The injection points mirror the C2 boundary observation:
# :git raises before any SHA is resolved, :config raises after the base SHA resolves.
module FailureOutputInjection
  THREAD_KEY = :jobcompat_failure_output_injection

  class << self
    def state
      Thread.current[THREAD_KEY] || {}
    end

    def with(cap: nil, point: nil, count: 12)
      previous = Thread.current[THREAD_KEY]
      Thread.current[THREAD_KEY] = {cap: cap, point: point, count: count}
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

module CappedFailureOutput
  def json(envelope, budget: Jobcompat::Budget.new)
    super(envelope, budget: capped(budget))
  end

  def text(envelope, explanations: nil, policy: nil, budget: Jobcompat::Budget.new)
    super(envelope, explanations: explanations, policy: policy, budget: capped(budget))
  end

  private

  def capped(budget)
    cap = FailureOutputInjection.state[:cap]
    cap ? Jobcompat::Budget.new(output_bytes: cap) : budget
  end
end
Jobcompat::Formatter.singleton_class.prepend(CappedFailureOutput)

module InjectedGitRepositoryFailure
  def new(*arguments, **keywords)
    if FailureOutputInjection.state[:point] == :git
      raise Jobcompat::Error.syntax(FailureOutputInjection.diagnostics, [])
    end
    super
  end
end
Jobcompat::GitRepository.singleton_class.prepend(InjectedGitRepositoryFailure)

module InjectedConfigFailure
  def load(*arguments, **keywords)
    if FailureOutputInjection.state[:point] == :config
      raise Jobcompat::Error.syntax(FailureOutputInjection.diagnostics, [])
    end
    super
  end
end
Jobcompat::Config.singleton_class.prepend(InjectedConfigFailure)

class CliFailureOutputBoundaryTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  LIB = File.expand_path("../../lib", __dir__)
  LIMIT_MESSAGE = "Report exceeds the output size limit"
  ARGUMENTS = ["check", "--base", "HEAD", "--format"].freeze

  SUBPROCESS = <<~'RUBY'
    require "jobcompat"
    CAP = Integer(ARGV[1], 10)
    DIAGNOSTICS = (1..12).map do |line|
      {category: "parse_error", message: "app/sample.rb:#{line}: expected an expression",
       location: {revision: "head", path: "app/sample.rb", line: line, column: 1, role: "syntax_error"}}
    end
    module Cap
      def json(envelope, budget: Jobcompat::Budget.new)
        super(envelope, budget: Jobcompat::Budget.new(output_bytes: CAP))
      end

      def text(envelope, explanations: nil, policy: nil, budget: Jobcompat::Budget.new)
        super(envelope, explanations: explanations, policy: policy, budget: Jobcompat::Budget.new(output_bytes: CAP))
      end
    end
    Jobcompat::Formatter.singleton_class.prepend(Cap)
    module ConfigFailure
      def load(*arguments, **keywords)
        raise Jobcompat::Error.syntax(DIAGNOSTICS, [])
      end
    end
    Jobcompat::Config.singleton_class.prepend(ConfigFailure)
    exit Jobcompat::CLI.start(["check", "--base", "HEAD", "--format", ARGV[0]], stdout: $stdout, stderr: $stderr)
  RUBY

  %w[text json].each do |format|
    define_method("test_#{format}_failure_report_within_the_budget_is_unchanged") do
      nominal = report(format)
      assert_includes nominal, "expected an expression"

      code, stdout, stderr = invoke(format, cap: nominal.bytesize)

      assert_equal 2, code
      assert_equal nominal, stream_for(format, stdout, stderr)
      assert_equal "", other_stream_for(format, stdout, stderr)
    end

    define_method("test_#{format}_failure_report_one_byte_short_returns_bounded_resource_limit_report") do
      nominal = report(format)

      code, stdout, stderr = invoke(format, cap: nominal.bytesize - 1)
      bounded = stream_for(format, stdout, stderr)

      assert_equal 2, code
      assert_equal "", other_stream_for(format, stdout, stderr)
      assert_includes bounded, "resource_limit"
      assert_includes bounded, LIMIT_MESSAGE
      refute_includes bounded, "expected an expression"
      assert_operator bounded.bytesize, :<, nominal.bytesize
      if format == "json"
        envelope = JSON.parse(bounded)
        assert_equal 3, envelope.fetch("schema_version")
        assert_equal "failed", envelope.fetch("status")
        assert_equal [], envelope.fetch("findings")
        diagnostic, = envelope.fetch("diagnostics")
        assert_equal "resource_limit", diagnostic.fetch("category")
        assert_includes diagnostic.fetch("message"), LIMIT_MESSAGE
        assert_match(/\A[0-9a-f]{40}\z/, envelope.dig("comparison", "base", "sha"))
      else
        assert_match(/\Aresource_limit:/, bounded)
      end
    end

    define_method("test_#{format}_fallback_boundary_is_exact_and_never_recursive") do
      nominal = report(format)
      smallest = bounded_report(format, nominal.bytesize - 1).bytesize
      smallest -= 1 while smallest > 1 && bounded_report(format, smallest - 1)

      code, stdout, stderr = invoke(format, cap: smallest)
      fallback = stream_for(format, stdout, stderr)
      assert_equal 2, code
      assert_equal "", other_stream_for(format, stdout, stderr)
      assert_includes fallback, LIMIT_MESSAGE
      assert_operator fallback.bytesize, :<=, smallest
      assert_operator fallback.bytesize, :<, nominal.bytesize

      stdout = StringIO.new
      stderr = StringIO.new
      code = FailureOutputInjection.with(cap: smallest - 1, point: :config, count: 12) do
        Jobcompat::CLI.start(ARGUMENTS + [format], stdout: stdout, stderr: stderr)
      end

      assert_equal 2, code
      assert_equal "", stdout.string
      assert_equal "", stderr.string
    end

    define_method("test_#{format}_fallback_size_does_not_grow_with_the_original_diagnostics") do
      cap = format == "json" ? 2_000 : 500
      small_code, small_stdout, small_stderr = invoke(format, cap: cap, count: 12)
      large_code, large_stdout, large_stderr = invoke(format, cap: cap, count: 1_000)

      assert_equal 2, small_code
      assert_equal 2, large_code
      fallback = stream_for(format, small_stdout, small_stderr)
      assert_includes fallback, LIMIT_MESSAGE
      assert_equal fallback, stream_for(format, large_stdout, large_stderr)
      refute_includes fallback, "expected an expression"
    end

    define_method("test_#{format}_cli_process_exits_two_when_the_failure_report_exceeds_the_budget") do
      nominal = report(format)

      stdout, stderr, status = Open3.capture3(
        RbConfig.ruby, "-I", LIB, "-e", SUBPROCESS, format, (nominal.bytesize - 1).to_s, chdir: ROOT
      )

      assert_equal 2, status.exitstatus, "#{stdout}\n#{stderr}"
      refute_includes stdout + stderr, "expected an expression"
      refute_includes stdout + stderr, "in 'Jobcompat::CLI#failure'"
      if format == "json"
        assert_equal "", stderr
        assert_equal "resource_limit", JSON.parse(stdout).fetch("diagnostics").first.fetch("category")
      else
        assert_equal "", stdout
        assert_includes stderr, LIMIT_MESSAGE
      end
    end
  end

  def test_json_fallback_before_sha_resolution_keeps_unresolved_shas_null
    nominal = report("json", point: :git)

    code, stdout, = invoke("json", cap: nominal.bytesize - 1, point: :git)

    assert_equal 2, code
    envelope = JSON.parse(stdout)
    assert_equal "resource_limit", envelope.fetch("diagnostics").first.fetch("category")
    assert_nil envelope.dig("comparison", "base", "sha")
    assert_nil envelope.dig("comparison", "head", "sha")
  end

  private

  def report(format, point: :config)
    stream_for(format, *invoke(format, point: point))
  end

  def invoke(format, cap: nil, point: :config, count: 12)
    stdout = StringIO.new
    stderr = StringIO.new
    arguments = ARGUMENTS + [format]
    code = FailureOutputInjection.with(cap: cap, point: point, count: count) do
      Jobcompat::CLI.start(arguments, stdout: stdout, stderr: stderr)
    end
    [code, stdout.string, stderr.string]
  end

  def bounded_report(format, cap)
    stream = stream_for(format, *invoke(format, cap: cap))
    stream.empty? ? nil : stream
  rescue Jobcompat::Error
    nil
  end

  def stream_for(format, *streams)
    stdout, stderr = streams.last(2)
    format == "json" ? stdout : stderr
  end

  def other_stream_for(format, *streams)
    stdout, stderr = streams.last(2)
    format == "json" ? stderr : stdout
  end
end
