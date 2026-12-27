# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "stringio"
require_relative "../../lib/jobcompat"
require_relative "../test_helper" # JsonLayout: the JSON layout oracle shared by the tests

# Thread-local injection for output encoding boundary tests: failure diagnostics
# that may carry text in another encoding, an optional reduced output budget for
# Formatter renders, a render counter and a ledger that pairs the bytes each
# completed render charged with the bytes it produced.
module FailureEncodingInjection
  THREAD_KEY = :jobcompat_failure_encoding_injection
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
      state[:diagnostics] || (1..state.fetch(:count, 12)).map do
        {category: "parse_error", message: "ordinary diagnostic for a fixture", location: nil}
      end
    end

    def failure
      Jobcompat::Error.syntax(diagnostics, [])
    end
  end
end

module EncodingBoundaryCappedOutput
  Render = Struct.new(:charged_bytes, :charged_entries, :actual_bytes)

  def json(envelope, budget: Jobcompat::Budget.new)
    state = FailureEncodingInjection.state
    limited = encoding_budget(budget)
    state[:renders] << :render if state[:renders]
    output = super(envelope, budget: limited)
    state[:ledger] << render_ledger(limited, output) if state[:ledger]
    output
  end

  def text(envelope, explanations: nil, policy: nil, budget: Jobcompat::Budget.new)
    state = FailureEncodingInjection.state
    limited = encoding_budget(budget)
    state[:renders] << :render if state[:renders]
    output = super(envelope, explanations: explanations, policy: policy, budget: limited)
    state[:ledger] << render_ledger(limited, output) if state[:ledger]
    output
  end

  private

  def encoding_budget(budget)
    state = FailureEncodingInjection.state
    limits = {}
    limits[:output_bytes] = state[:cap] if state[:cap]
    limits[:output_entries] = state[:entries] if state[:entries]
    limits.empty? ? budget : Jobcompat::Budget.new(**limits)
  end

  def render_ledger(budget, output)
    Render.new(budget.count(:output_bytes), budget.count(:output_entries), output.bytesize)
  end
end
Jobcompat::Formatter.singleton_class.prepend(EncodingBoundaryCappedOutput)

module InjectedEncodingGitFailure
  BASE_SHA = "1" * 40
  HEAD_SHA = "2" * 40

  # Stands in for the repository so that these tests never depend on real Git state.
  class FakeRepository
    def resolve(_reference, label)
      state = FailureEncodingInjection.state
      raise FailureEncodingInjection.failure if state[:point] == :head && label.to_s == "head"

      label.to_s == "head" ? HEAD_SHA : BASE_SHA
    end
  end

  def new(*arguments, **keywords)
    point = FailureEncodingInjection.state[:point]
    raise FailureEncodingInjection.failure if point == :git
    return FakeRepository.new if point

    super
  end
end
Jobcompat::GitRepository.singleton_class.prepend(InjectedEncodingGitFailure)

module InjectedEncodingConfig
  def load(*arguments, **keywords)
    state = FailureEncodingInjection.state
    raise FailureEncodingInjection.failure if state[:point] == :config
    return FailureEncodingInjection::Path.new(state[:config_path]) if state.key?(:config_path)

    super
  end
end
Jobcompat::Config.singleton_class.prepend(InjectedEncodingConfig)

module InjectedEncodingSnapshotFailure
  def initialize(*arguments, **keywords)
    raise FailureEncodingInjection.failure if FailureEncodingInjection.state[:point] == :snapshot

    super
  end
end
Jobcompat::SnapshotBuilder.prepend(InjectedEncodingSnapshotFailure)

class CliFailureEncodingBoundaryTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  LIB = File.join(ROOT, "lib")
  OMITTED = "[reference omitted: output limit]"
  LATIN1 = "caf\u00E9".encode("ISO-8859-1").freeze
  ENCODINGS = {
    "ascii" => "caf",
    "utf8" => "caf\u00E9",
    "latin1" => LATIN1,
    "windows31j" => "\u{65E5}\u{672C}\u{8A9E}".encode("Windows-31J")
  }.freeze
  CONVERTED_REFERENCES = {
    "latin1" => LATIN1,
    "utf16le" => "caf\u00E9".encode("UTF-16LE"),
    "iso2022jp" => "\u65E5\u672C\u8A9E".encode("ISO-2022-JP"),
    "big5hkscs" => "\u1EBE".encode("Big5-HKSCS") * 100
  }.freeze
  SWEEP_CODE_POINTS = [0x00, 0x0A, 0x22, 0x5C, 0x7F, 0x80, 0x81, 0xA4, 0xE9, 0x20AC, 0x2028, 0x65E5, 0x1F600, 0x10FFFF].freeze

  SUBPROCESS = <<~'RUBY'
    require "jobcompat"
    CAP = Integer(ARGV[0], 10)
    LATIN1_HEAD = "caf\u00E9".encode("ISO-8859-1")
    DIAGNOSTICS = (1..12).map { {category: "parse_error", message: "ordinary diagnostic for a fixture", location: nil} }

    class FixtureRepository
      def resolve(_reference, label)
        raise Jobcompat::Error.syntax(DIAGNOSTICS, []) if label == "head"

        "1" * 40
      end
    end

    module FixtureOutput
      def json(envelope, budget: Jobcompat::Budget.new)
        super(envelope, budget: Jobcompat::Budget.new(output_bytes: CAP))
      end
    end

    module FixtureGit
      def new(*arguments, **keywords)
        FixtureRepository.new
      end
    end

    module FixtureConfig
      def load(*arguments, **keywords)
        Struct.new(:display_path).new(nil)
      end
    end
    Jobcompat::Formatter.singleton_class.prepend(FixtureOutput)
    Jobcompat::GitRepository.singleton_class.prepend(FixtureGit)
    Jobcompat::Config.singleton_class.prepend(FixtureConfig)
    exit Jobcompat::CLI.start(["check", "--base", "HEAD", "--head", LATIN1_HEAD, "--format", "json"], stdout: $stdout, stderr: $stderr)
  RUBY

  def test_json_bytes_counts_the_utf8_bytes_json_generate_produces
    samples = [
      "", "plain ascii", "café 日本語",
      LATIN1,
      ("\u00E9" * 5_000).encode("ISO-8859-1"),
      "\u0080\u009F".encode("ISO-8859-1"),
      "\u20AC".encode("ISO-8859-15"),
      "\u03B1\u03B2\u03B3".encode("ISO-8859-7"),
      "Привет".encode("KOI8-R"),
      "\u{65E5}\u{672C}\u{8A9E}".encode("Windows-31J"),
      "\"\u00E9\"\n".encode("ISO-8859-1")
    ]

    samples.each do |sample|
      assert_equal JSON.generate(sample).bytesize, Jobcompat::Formatter.json_bytes(sample), sample.encoding.name
    end
    assert_equal 7, Jobcompat::Formatter.json_bytes(LATIN1)
    assert_equal 10_002, Jobcompat::Formatter.json_bytes(("\u00E9" * 5_000).encode("ISO-8859-1"))
    # Bytes that cannot be read as a character are measured as the `\xNN`
    # they are written as.
    assert_equal 7, Jobcompat::Formatter.json_bytes("\xE9".b.force_encoding("UTF-8"))
  end

  # JSON.generate converts text in any other encoding to UTF-8 before it
  # escapes it: fixed width, stateful, or pairs its regexp definitions reject.
  # A character that straddles a conversion window is measured as a whole.
  def test_json_bytes_counts_the_bytes_json_generate_produces_after_conversion
    window = Jobcompat::Formatter::CONVERTED_WINDOW
    stateful = "\u65E5".encode("ISO-2022-JP")
    straddling = (0..8).map { |offset| (("a" * (window - 4 + offset)).b + (stateful * 2).b).force_encoding("ISO-2022-JP") }
    (0..4).each do |offset|
      straddling << ("a" * (window / 2 - 2 + offset)).encode("UTF-16LE") + "\u{1F600}".encode("UTF-16LE") + "b".encode("UTF-16LE")
    end
    samples = [
      "caf\u00E9".encode("UTF-16LE"), "caf\u00E9".encode("UTF-16"), "a\u{10FFFF}".encode("UTF-32LE"),
      "\u65E5\u672C\u8A9E".encode("ISO-2022-JP"), "a\u65E5\"\\\n".encode("ISO-2022-JP"),
      "\u1EBE".encode("Big5-HKSCS") * 4_000,
      "\u{5341}\"\\\n".encode("Windows-31J"),
      "\"\u00E9\"\\\n\t".encode("ISO-8859-1")
    ] + straddling

    samples.each do |sample|
      assert_equal JSON.generate(sample).bytesize, Jobcompat::Formatter.json_bytes(sample), sample.encoding.name
    end
    assert_equal 7, Jobcompat::Formatter.json_bytes("caf\u00E9".encode("UTF-16LE"))
    assert_equal 11, Jobcompat::Formatter.json_bytes("\u65E5\u672C\u8A9E".encode("ISO-2022-JP"))
    assert_equal 12_002, Jobcompat::Formatter.json_bytes("\u1EBE".encode("Big5-HKSCS") * 4_000)
  end

  # Text the generator refuses is written as ASCII byte escapes and measured
  # in that display form, so the measure is the size of what is written.
  def test_json_bytes_measures_text_json_generate_refuses_in_its_display_form
    window = Jobcompat::Formatter::CONVERTED_WINDOW
    samples = [
      "\xE9".b.force_encoding("UTF-8"),
      "\xE9".b.force_encoding("US-ASCII"),
      "\x81".b.force_encoding("Windows-1252"),
      "\x93".b.force_encoding("Windows-31J"),
      "\x00\xD8".b.force_encoding("UTF-16LE"),
      "caf\xE9".b,
      ("a" * (window + 10) + "\x81").force_encoding("Windows-1252")
    ]

    samples.each do |sample|
      assert_equal JSON.generate(byte_display(sample)).bytesize, Jobcompat::Formatter.json_bytes(sample), sample.encoding.name
      assert_raises(JSON::GeneratorError) { JSON.generate(sample) }
    end
  end

  # Measuring must not run the generator on the text itself: for binary text
  # the generator warns before anything is written.
  def test_measuring_text_writes_no_warning
    script = 'require "jobcompat"; Jobcompat::Formatter.json_bytes("caf\xC3\xA9".b); $stderr.print "measured"'
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", script)

    assert_equal true, status.success?
    assert_equal "", out
    assert_equal "measured", err
  end

  # Every encoding Ruby knows: characters alone, repeated, next to JSON
  # escapes and placed across conversion-window boundaries.
  def test_json_bytes_agrees_with_json_generate_in_every_encoding
    window = Jobcompat::Formatter::CONVERTED_WINDOW
    Encoding.list.each do |encoding|
      shapes = SWEEP_CODE_POINTS.filter_map do |code_point|
        text = code_point.chr(Encoding::UTF_8)
        begin
          text.encode(encoding)
        rescue EncodingError
          next
        end
        [text, text * 3, "\"#{text}\"\n\\#{text}"] + [0, 1, 2, 3, 5, 7].map { |k| "a" * (window - k) + text * 3 + "\n" + text + "\n" + text }
      end.flatten(1)
      shapes << "ab\"c\\d\ne\x01\x1f" << "a" * (window * 2 + 3)

      shapes.each do |shape|
        sample = shape.encode(encoding)
        # The approved rule, written without the formatter's own code: text
        # that converts is measured converted, any other text as its bytes.
        # JSON.generate alone follows it only from json 2.9; json 2.7.2 writes
        # the raw bytes of valid text it cannot convert.
        written = begin
          sample.encode(Encoding::UTF_8)
        rescue EncodingError
          byte_display(sample)
        end
        expected = begin
          JSON.generate(written).bytesize
        rescue JSON::GeneratorError
          JSON.generate(byte_display(sample)).bytesize
        end
        assert_equal expected, Jobcompat::Formatter.json_bytes(sample),
          "#{encoding.name} #{sample.bytes.first(8).map { |byte| format("%02X", byte) }.join(" ")}"
      rescue EncodingError
        next
      end
    end
  end

  def test_completed_json_report_is_refused_one_byte_short_of_its_actual_size
    CONVERTED_REFERENCES.each_value do |reference|
      envelope = completed_envelope(reference)
      report = Jobcompat::Formatter.json(envelope)

      assert_equal JsonLayout.pretty_json(envelope) + "\n", report
      assert_equal reference.encode("UTF-8"), JSON.parse(report).dig("comparison", "head", "ref")
      size = report.bytesize
      assert_equal report, Jobcompat::Formatter.json(envelope, budget: Jobcompat::Budget.new(output_bytes: size))
      assert_equal report, Jobcompat::Formatter.json(envelope, budget: Jobcompat::Budget.new(output_bytes: size + 1))
      error = assert_raises(Jobcompat::Error) do
        Jobcompat::Formatter.json(envelope, budget: Jobcompat::Budget.new(output_bytes: size - 1))
      end
      assert_equal "resource_limit", error.category
    end
  end

  # A valid ISO-8859-1 head reference is 4 bytes as given and 5 bytes once it is
  # written as UTF-8, so the bounded report needs 614 bytes.
  def test_json_fallback_writes_the_latin1_counterexample_only_within_its_actual_size
    code, stdout, stderr, renders, ledger = invoke("json", point: :head, head: LATIN1, cap: 614)

    assert_equal 2, code
    assert_equal "", stderr
    assert_complete_fallback(stdout, head: "caf\u00E9")
    assert_equal 614, stdout.bytesize
    assert_equal 2, renders
    assert_equal [EncodingBoundaryCappedOutput::Render.new(614, 25, 614)], ledger

    code, stdout, stderr, renders, ledger = invoke("json", point: :head, head: LATIN1, cap: 613)

    assert_equal 2, code
    assert_equal "", stdout
    assert_equal "", stderr
    assert_equal 2, renders
    assert_empty ledger

    code, stdout, stderr, renders, ledger = invoke("json", point: :head, head: LATIN1, cap: 615)

    assert_equal 2, code
    assert_equal "", stderr
    assert_complete_fallback(stdout, head: "caf\u00E9")
    assert_equal 614, stdout.bytesize
    assert_equal 2, renders
    assert_equal [EncodingBoundaryCappedOutput::Render.new(614, 25, 614)], ledger
  end

  def test_cli_process_exit_status_for_the_latin1_counterexample
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", SUBPROCESS, "613", chdir: ROOT)

    assert_equal 2, status.exitstatus
    assert_equal 0, out.bytesize
    assert_equal 0, err.bytesize

    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", SUBPROCESS, "614", chdir: ROOT)

    assert_equal 2, status.exitstatus
    assert_equal "", err
    # The JSON stream is UTF-8 whatever the locale of either process is.
    assert_complete_fallback(out.b.force_encoding("UTF-8"), head: "caf\u00E9")
    assert_equal 614, out.bytesize
  end

  {base: :config, head: :head, path: :snapshot}.each do |field, point|
    expected = {
      base: {base: nil, base_sha: InjectedEncodingGitFailure::BASE_SHA, head: "HEAD", head_sha: nil, path: nil},
      head: {base: "HEAD", base_sha: InjectedEncodingGitFailure::BASE_SHA, head: nil, head_sha: nil, path: nil},
      path: {base: "HEAD", base_sha: InjectedEncodingGitFailure::BASE_SHA, head: "HEAD", head_sha: InjectedEncodingGitFailure::HEAD_SHA, path: nil}
    }.fetch(field)

    keyword = {base: :base, head: :head, path: :config_path}.fetch(field)
    ENCODINGS.each do |encoding, value|
      define_method("test_json_fallback_#{field}_in_#{encoding}_is_charged_the_bytes_it_writes") do
        fields = {keyword => value}
        _, nominal, = invoke("json", point: point, **fields)

        assert_exact_fallback(point: point, fields: fields, limit: nominal.bytesize - 1,
          expected: expected.merge(field => value.encode("UTF-8")))
      end
    end
  end

  # A reference in an encoding the regexp definitions reject is still
  # converted by the generator; the CLI charges the bytes it writes.
  {
    "big5hkscs" => ["\u1EBE".encode("Big5-HKSCS") * 100, "\u1EBE" * 100]
  }.each do |encoding, (reference, written)|
    define_method("test_json_fallback_head_in_#{encoding}_is_charged_the_bytes_it_writes") do
      _, nominal, = invoke("json", point: :head, head: reference)

      assert_exact_fallback(point: :head, fields: {head: reference}, limit: nominal.bytesize - 1, expected: {head: written})
    end
  end

  {
    "latin1" => {255 => ("\u00E9" * 255).encode("ISO-8859-1"), 256 => ("\u00E9" * 256).encode("ISO-8859-1"),
      257 => ("\u00E9" * 257).encode("ISO-8859-1")},
    "utf8" => {255 => "\u00E9" * 127 + "x", 256 => "\u00E9" * 128, 257 => "\u00E9" * 128 + "x"}
  }.each do |encoding, sizes|
    sizes.each do |size, value|
      define_method("test_json_fallback_#{encoding}_reference_of_#{size}_source_bytes") do
        head = size <= 256 ? value.encode("UTF-8") : OMITTED
        _, nominal, = invoke("json", point: :head, head: value)

        assert_exact_fallback(point: :head, fields: {head: value}, limit: nominal.bytesize - 1, expected: {head: head})
      end
    end
  end

  def test_json_normal_failure_report_is_refused_one_byte_short_of_its_actual_size
    diagnostics = (1..12).map { {category: "parse_error", message: LATIN1, location: nil} }
    code, nominal, stderr, renders, ledger = invoke("json", point: :head, diagnostics: diagnostics)

    assert_equal 2, code
    assert_equal "", stderr
    assert_equal ["parse_error"] * 12, JSON.parse(nominal).fetch("diagnostics").map { |diagnostic| diagnostic.fetch("category") }
    assert_equal ["caf\u00E9"] * 12, JSON.parse(nominal).fetch("diagnostics").map { |diagnostic| diagnostic.fetch("message") }
    assert_equal 1, renders
    size = nominal.bytesize

    code, stdout, stderr, renders, ledger = invoke("json", point: :head, diagnostics: diagnostics, cap: size)

    assert_equal 2, code
    assert_equal nominal, stdout
    assert_equal "", stderr
    assert_equal 1, renders
    assert_equal [EncodingBoundaryCappedOutput::Render.new(size, ledger.first.charged_entries, size)], ledger

    code, stdout, stderr, renders, ledger = invoke("json", point: :head, diagnostics: diagnostics, cap: size - 1)

    assert_equal 2, code
    assert_equal "", stderr
    assert_operator stdout.bytesize, :<=, size - 1
    assert_complete_fallback(stdout, head: "HEAD")
    assert_equal 2, renders

    code, stdout, stderr, = invoke("json", point: :head, diagnostics: diagnostics, cap: size + 1)

    assert_equal 2, code
    assert_equal nominal, stdout
  end

  # Text lines are written in the encoding of their own bytes, without
  # conversion, so a multibyte UTF-8 diagnostic is charged what it writes.
  def test_text_failure_report_is_charged_the_bytes_it_writes
    message = "caf\u00E9"
    diagnostics = (1..12).map { {category: "parse_error", message: message, location: nil} }
    code, stdout, nominal, renders, ledger = invoke("text", point: :head, diagnostics: diagnostics)

    assert_equal 2, code
    assert_equal "", stdout
    assert_equal ("parse_error: #{message}\n") * 12, nominal
    assert_equal 1, renders
    size = nominal.bytesize

    code, stdout, report, renders, ledger = invoke("text", point: :head, diagnostics: diagnostics, cap: size)

    assert_equal 2, code
    assert_equal "", stdout
    assert_equal nominal, report
    assert_equal 1, renders
    assert_equal [EncodingBoundaryCappedOutput::Render.new(size, ledger.first.charged_entries, size)], ledger

    code, stdout, report, renders, = invoke("text", point: :head, diagnostics: diagnostics, cap: size - 1)

    assert_equal 2, code
    assert_equal "", stdout
    assert_equal "resource_limit: Report exceeds the output size limit of #{size - 1} bytes.\n", report
    assert_equal 2, renders

    code, stdout, report, = invoke("text", point: :head, diagnostics: diagnostics, cap: size + 1)

    assert_equal 2, code
    assert_equal nominal, report
  end

  # With 25 entries the first report stops at the entry limit, so the bounded
  # report names that limit: it needs 608 bytes and 25 entries together.
  def test_json_fallback_needs_its_bytes_and_entries_together
    code, stdout, stderr, renders, ledger = invoke("json", point: :head, head: LATIN1, cap: 608, entries: 25)

    assert_equal 2, code
    assert_equal "", stderr
    assert_complete_fallback(stdout, head: "caf\u00E9")
    assert_equal "Report exceeds the output entry limit of 25.", JSON.parse(stdout).dig("diagnostics", 0, "message")
    assert_equal 608, stdout.bytesize
    assert_equal 2, renders
    assert_equal [EncodingBoundaryCappedOutput::Render.new(608, 25, 608)], ledger

    [[607, 25], [608, 24]].each do |cap, entries|
      code, stdout, stderr, renders, = invoke("json", point: :head, head: LATIN1, cap: cap, entries: entries)

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal "", stderr
      assert_equal 2, renders
    end
  end

  private

  # The display of bytes the generator refuses: every byte outside ASCII is
  # `\xNN` and ASCII bytes are kept.
  def byte_display(string)
    string.bytes.map { |byte| byte < 0x80 ? byte.chr("ASCII-8BIT") : format("\\x%02X", byte) }.join.b
  end

  def completed_envelope(head)
    {schema_version: 3, tool: {name: "jobcompat", version: Jobcompat::VERSION}, status: "completed",
      comparison: {deployment_model: "rolling", base: {ref: "HEAD", sha: "1" * 40}, head: {ref: head, sha: "2" * 40}},
      configuration: {path: nil}, findings: [], suppressions: [], workers: [], diagnostics: [],
      summary: {errors: 0, warnings: 0}}
  end

  def invoke(format, point: :config, base: "HEAD", head: "HEAD", config_path: nil, diagnostics: nil, cap: nil, entries: nil)
    stdout = StringIO.new(+"")
    stderr = StringIO.new(+"")
    renders = []
    ledger = []
    code = FailureEncodingInjection.with(point: point, config_path: config_path, diagnostics: diagnostics, cap: cap,
      entries: entries, renders: renders, ledger: ledger) do
      Jobcompat::CLI.start(["check", "--base", base, "--head", head, "--format", format], stdout: stdout, stderr: stderr)
    end
    [code, stdout.string, stderr.string, renders.size, ledger]
  end

  # The bounded report names the limit it ran into, so its size and its text
  # follow that limit. Returns the report written at the least limit that is
  # equal to the size of the report it admits.
  def admitted_fallback(point:, fields:, limit:)
    loop do
      _, stdout, = invoke("json", point: point, cap: limit, **fields)
      flunk "no bounded report at limit #{limit}" if stdout.empty?
      return stdout if stdout.bytesize == limit

      limit = stdout.bytesize
    end
  end

  # The bounded report needs N bytes. N is taken from the report itself: N
  # admits it, N - 1 stops without output and N + 1 admits it again.
  def assert_exact_fallback(point:, fields:, limit:, expected:)
    reference = admitted_fallback(point: point, fields: fields, limit: limit)
    refute_equal "", reference
    assert_complete_fallback(reference, **expected)
    size = reference.bytesize

    code, stdout, stderr, renders, ledger = invoke("json", point: point, cap: size, **fields)

    assert_equal 2, code
    assert_equal "", stderr
    assert_equal reference, stdout
    assert_equal 2, renders
    assert_equal [size], ledger.map(&:charged_bytes)
    assert_equal [size], ledger.map(&:actual_bytes)

    code, stdout, stderr, renders, = invoke("json", point: point, cap: size - 1, **fields)

    assert_equal 2, code
    assert_equal "", stdout
    assert_equal "", stderr
    assert_equal 2, renders

    code, stdout, stderr, renders, ledger = invoke("json", point: point, cap: size + 1, **fields)

    assert_equal 2, code
    assert_equal "", stderr
    assert_equal size, stdout.bytesize
    assert_complete_fallback(stdout, **expected)
    assert_equal [size], ledger.map(&:charged_bytes)
  end

  def assert_complete_fallback(output, base: "HEAD", base_sha: InjectedEncodingGitFailure::BASE_SHA, head: OMITTED,
    head_sha: nil, path: nil)
    envelope = JSON.parse(output)
    assert_equal 3, envelope.fetch("schema_version")
    assert_equal "failed", envelope.fetch("status")
    assert_equal ["resource_limit"], envelope.fetch("diagnostics").map { |diagnostic| diagnostic.fetch("category") }
    assert_nil envelope.dig("diagnostics", 0, "location")
    assert_match(/\AReport exceeds the output (?:size limit of \d+ bytes|entry limit of \d+)\.\z/, envelope.dig("diagnostics", 0, "message"))
    assert_equal "rolling", envelope.dig("comparison", "deployment_model")
    assert_value base, envelope.dig("comparison", "base", "ref")
    assert_value base_sha, envelope.dig("comparison", "base", "sha")
    assert_value head, envelope.dig("comparison", "head", "ref")
    assert_value head_sha, envelope.dig("comparison", "head", "sha")
    assert_value path, envelope.dig("configuration", "path")
    assert_equal [], envelope.fetch("findings")
    assert_equal [], envelope.fetch("suppressions")
    assert_equal [], envelope.fetch("workers")
    assert_nil envelope.fetch("summary")
  end

  def assert_value(expected, actual)
    expected.nil? ? assert_nil(actual) : assert_equal(expected, actual)
  end
end
