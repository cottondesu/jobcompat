# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/jobcompat"
require_relative "../support/temporary_repository"

# C2-R8 (C2-V5 residual E-7): text and JSON measurement never convert or
# generate a text whole before the budget admits it, whatever made its
# conversion fail. Valid text whose characters do not convert, text whose
# conversion fails at the end, and text that has no converter are measured as
# opaque bytes, one bounded window at a time, with the display the bytes
# already had; a converter that has no mapping for a character is never
# asked for a second, whole attempt. The budget is reduced only inside the
# child process under test; production limits are unchanged.
module ConversionCappedLedger
  LEDGER = <<~'RUBY'
    require "jobcompat"
    CAP_BYTES = ENV.key?("JC_TEST_CAP_BYTES") ? Integer(ENV.fetch("JC_TEST_CAP_BYTES"), 10) : nil
    CAP_ENTRIES = ENV.key?("JC_TEST_CAP_ENTRIES") ? Integer(ENV.fetch("JC_TEST_CAP_ENTRIES"), 10) : nil
    module ConversionCappedOutput
      def text(envelope, explanations: nil, policy: nil, budget: Jobcompat::Budget.new)
        render("text") { |capped| super(envelope, explanations: explanations, policy: policy, budget: capped) }
      end

      def json(envelope, budget: Jobcompat::Budget.new)
        render("json") { |capped| super(envelope, budget: capped) }
      end

      private

      # Every render uses the capped budget and is recorded with the bytes and
      # entries it charged, the bytes it produced and how it ended.
      def render(format)
        capped = Jobcompat::Budget.new(**{output_bytes: CAP_BYTES, output_entries: CAP_ENTRIES}.compact)
        record = {format: format, result: "rendered"}
        output = yield(capped)
        record[:rendered_bytes] = output.bytesize
        output
      rescue Jobcompat::Error => error
        record[:result] = error.category
        raise
      ensure
        if capped
          record[:bytes] = capped.count(:output_bytes)
          record[:entries] = capped.count(:output_entries)
          File.open(ENV.fetch("JC_TEST_LEDGER"), "a") { |io| io.puts JSON.generate(record) }
        end
      end
    end
    Jobcompat::Formatter.singleton_class.prepend(ConversionCappedOutput)
  RUBY
end

# Records every string handed to JSON.generate and every whole-string
# conversion, with the stage it happened in: while the formatter measured a
# scalar, or while it rendered an admitted report.
module ConversionMeasureTrace
  TRACE = <<~'RUBY'
    require "jobcompat"
    module TraceRecord
      def self.record(kind, bytes)
        stage = Thread.current[:stage]
        File.open(ENV.fetch("JC_TRACE"), "a") { |io| io.puts "#{stage} #{kind} #{bytes}" } if stage
      end
    end

    module MeasureTrace
      def escaped_bytes(line)
        in_stage("measure") do
          TraceRecord.record("input", line.bytesize)
          super(line)
        end
      end

      def json_bytes(value)
        in_stage("measure") do
          TraceRecord.record("input", value.is_a?(String) ? value.bytesize : 0)
          super(value)
        end
      end

      def text(envelope, explanations: nil, policy: nil, budget: Jobcompat::Budget.new)
        in_stage("render") { super }
      end

      def json(envelope, budget: Jobcompat::Budget.new)
        in_stage("render") { super }
      end

      private

      def in_stage(stage)
        previous = Thread.current[:stage]
        Thread.current[:stage] = stage
        yield
      ensure
        Thread.current[:stage] = previous
      end
    end
    Jobcompat::Formatter.singleton_class.prepend(MeasureTrace)

    module GenerateTrace
      def generate(object, *arguments)
        TraceRecord.record("generate", object.bytesize) if object.is_a?(String)
        super
      end
    end
    JSON.singleton_class.prepend(GenerateTrace)

    module EncodeTrace
      def encode(*arguments)
        TraceRecord.record("encode", bytesize)
        super
      end
    end
    String.prepend(EncodeTrace)
  RUBY
end

# Sizes of the strings JSON.generate receives while a test collects them.
module ConversionGeneratedSizes
  def generate(object, *arguments)
    Thread.current[:generated_sizes] << object.bytesize if object.is_a?(String) && Thread.current[:generated_sizes]
    super
  end
end
JSON.singleton_class.prepend(ConversionGeneratedSizes)

# Sizes of the strings String#encode receives while a test collects them.
module ConversionConvertedSizes
  def encode(*arguments)
    Thread.current[:converted_sizes] << bytesize if Thread.current[:converted_sizes]
    super
  end
end
String.prepend(ConversionConvertedSizes)

class CliConversionFallbackBoundaryTest < Minitest::Test
  include TemporaryRepository

  ROOT = File.expand_path("../..", __dir__)
  LIB = File.join(ROOT, "lib")
  EXE = File.join(ROOT, "exe/jobcompat")
  WINDOW = Jobcompat::Formatter::CONVERTED_WINDOW
  # One valid Windows-31J character (NEC row 13, cell 0x2D) that has no UTF-8
  # mapping, and one that has.
  UNMAPPED = "\x81\xAD".b.force_encoding(Encoding::Windows_31J).freeze
  MAPPED = "\x81\x40".b.force_encoding(Encoding::Windows_31J).freeze
  # The C2-V5 counterexamples: references of 4,116 bytes that end in a
  # character the conversion refuses.
  V5_UNMAPPED_REF = (("v5-diagnostic-" + "a" * 4100).b.force_encoding(Encoding::Windows_31J) + UNMAPPED).freeze
  V5_MAPPED_REF = (("v5-diagnostic-" + "a" * 4100).b.force_encoding(Encoding::Windows_31J) + MAPPED).freeze
  V5_EUC_TW_REF = (("v5-diagnostic-" + "a" * 4100).b.force_encoding(Encoding::EUC_TW) + "\xA1\xA1".b.force_encoding(Encoding::EUC_TW)).freeze
  SJIS_LOCALE = "ja_JP.SJIS"
  # A child Ruby is told its external encoding instead of relying on a locale.
  SJIS_OPTIONS = ["-E", "Windows-31J"].freeze
  EUC_TW_OPTIONS = ["-E", "EUC-TW"].freeze
  FAILURE_ENTRIES = 25
  OMITTED = "[reference omitted: output limit]"
  # A converted window is at most a few bytes longer than the window: the
  # character the previous window left open completes in it.
  WINDOW_SLACK = 8

  # ---- A. The C2-V5 counterexamples, real child processes --------------------------

  # T02 T04 T05: valid text whose character does not convert (Windows-31J
  # under its own locale) and text without a converter (EUC-TW) are measured
  # and shown as opaque bytes; nothing the size of the reference is converted
  # or generated before the budget admits it.
  def test_the_v5_windows31j_counterexample_is_measured_as_bounded_bytes
    with_committed_repository do |directory|
      env = sjis_env
      stdout, stderr, code, _ledger, trace = cli(directory, V5_UNMAPPED_REF, "--format", "json", env: env, trace: true)
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 2, code
      assert_equal "", stderr
      refute_backtrace stderr
      assert_equal 3, report["schema_version"]
      assert_equal "failed", report["status"]
      assert_equal ["git_error"], report["diagnostics"].map { |item| item["category"] }
      assert_equal opaque(V5_UNMAPPED_REF), report.dig("comparison", "head", "ref")
      assert_nil report.dig("comparison", "head", "sha")
      assert_equal "Head ref '#{opaque(V5_UNMAPPED_REF)}' does not resolve to a commit.", report["diagnostics"].first["message"]
      assert_measured_in_bounded_pieces trace, V5_UNMAPPED_REF, "JSON report"

      stdout, stderr, code, _ledger, trace = cli(directory, V5_UNMAPPED_REF, "--format", "text", env: env, trace: true)

      assert_equal 2, code
      assert_equal "", stdout
      refute_backtrace stderr
      assert_equal "git_error: Head ref '#{opaque(V5_UNMAPPED_REF)}' does not resolve to a commit.\n".b, stderr.b
      assert_measured_in_bounded_pieces trace, V5_UNMAPPED_REF, "text report"
      assert_empty measure_sizes(trace, "generate"), "text measurement generated JSON"
    end
  end

  def test_the_v5_euc_tw_counterexample_is_measured_as_bounded_bytes
    with_committed_repository do |directory|
      stdout, stderr, code, _ledger, trace = cli(directory, V5_EUC_TW_REF, "--format", "json", ruby_options: EUC_TW_OPTIONS, trace: true)
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 2, code
      assert_equal "", stderr
      refute_backtrace stderr
      assert_equal "failed", report["status"]
      assert_equal ["git_error"], report["diagnostics"].map { |item| item["category"] }
      assert_equal opaque(V5_EUC_TW_REF), report.dig("comparison", "head", "ref")
      assert_measured_in_bounded_pieces trace, V5_EUC_TW_REF, "JSON report"

      stdout, stderr, code, _ledger, trace = cli(directory, V5_EUC_TW_REF, "--format", "text", ruby_options: EUC_TW_OPTIONS, trace: true)

      assert_equal 2, code
      assert_equal "", stdout
      refute_backtrace stderr
      assert_equal "git_error: Head ref '#{opaque(V5_EUC_TW_REF)}' does not resolve to a commit.\n".b, stderr.b
      assert_measured_in_bounded_pieces trace, V5_EUC_TW_REF, "text report"
      assert_empty measure_sizes(trace, "generate"), "text measurement generated JSON"
    end
  end

  # T01 T17: a Windows-31J reference that converts keeps its UTF-8 display
  # and its bounded windowed measure.
  def test_a_convertible_windows31j_reference_keeps_its_utf8_display
    with_committed_repository do |directory|
      env = sjis_env
      stdout, stderr, code, _ledger, trace = cli(directory, V5_MAPPED_REF, "--format", "json", env: env, trace: true)
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 2, code
      assert_equal "", stderr
      refute_backtrace stderr
      assert_equal ["git_error"], report["diagnostics"].map { |item| item["category"] }
      assert_equal V5_MAPPED_REF.encode(Encoding::UTF_8), report.dig("comparison", "head", "ref")
      refute_includes stdout.b, "\\x"
      assert_empty measure_sizes(trace, "encode"), "JSON measurement converted a string in one step"
      assert_bounded measure_sizes(trace, "generate"), WINDOW + WINDOW_SLACK, "JSON measurement"

      stdout, stderr, code, _ledger, trace = cli(directory, V5_MAPPED_REF, "--format", "text", env: env, trace: true)

      assert_equal 2, code
      assert_equal "", stdout
      refute_backtrace stderr
      assert_equal "git_error: Head ref '#{V5_MAPPED_REF.encode(Encoding::UTF_8)}' does not resolve to a commit.\n".b, stderr.b
      assert_empty measure_sizes(trace, "generate"), "text measurement generated JSON"
      assert_empty measure_sizes(trace, "encode"), "text measurement converted a string in one step"
    end
  end

  # T02 T10: the result does not depend on the shell locale; the reference
  # bytes are the same whatever encoding the locale names.
  def test_unconvertible_text_is_shown_as_bytes_whatever_the_shell_locale
    with_committed_repository do |directory|
      ["json", "text"].each do |format|
        stdout, stderr, code, _ledger, trace = cli(directory, V5_UNMAPPED_REF, "--format", format, ruby_options: SJIS_OPTIONS, trace: true)

        assert_equal 2, code
        refute_backtrace stderr
        assert_measured_in_bounded_pieces trace, V5_UNMAPPED_REF, "#{format} report"
        if format == "json"
          assert_equal "", stderr
          assert_equal opaque(V5_UNMAPPED_REF), JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8)).dig("comparison", "head", "ref")
        else
          assert_equal "", stdout
          assert_equal "git_error: Head ref '#{opaque(V5_UNMAPPED_REF)}' does not resolve to a commit.\n".b, stderr.b
          assert_empty measure_sizes(trace, "generate"), "text measurement generated JSON"
        end
      end
    end
  end

  # ---- B. Every way a conversion can fail, in process ------------------------------

  # T02 T04 T05 T06 T07: valid text whose conversion fails at the first
  # window, after several windows, at the end of the input, or because no
  # converter exists is measured as its bytes, exactly, and nothing as large
  # as the text is converted or generated while it is measured.
  def test_valid_text_that_does_not_convert_is_measured_as_its_bytes
    each_unconvertible_sample do |label, sample, error|
      assert_predicate sample, :valid_encoding?, label
      assert_raises(error, label) { sample.encode(Encoding::UTF_8) }
      # How JSON.generate treats valid text it cannot convert depends on the
      # JSON library: json 2.7.2 writes the raw bytes of such a string when
      # they pass as UTF-8, later versions raise. The formatter converts on
      # its own, so the bytes it writes are asserted below instead.

      converted = capturing_converted_sizes do
        generated = capturing_generated_sizes do
          @text_bytes = Jobcompat::Formatter.escaped_bytes(sample)
        end
        assert_empty generated, "#{label}: text measurement generated JSON"
      end
      assert_empty converted, "#{label}: text measurement converted #{converted.max} bytes in one step"
      converted = capturing_converted_sizes do
        generated = capturing_generated_sizes do
          @json_bytes = Jobcompat::Formatter.json_bytes(sample)
        end
        assert_bounded generated, largest_bounded_input(sample), "#{label}: JSON measurement"
      end
      assert_empty converted, "#{label}: JSON measurement converted #{converted.max} bytes in one step"

      shown = Jobcompat::Formatter.safe_line(sample)
      assert_equal text_display_of_bytes(sample).b, shown.b, "#{label}: text display"
      assert_equal text_bytes_of_bytes(sample), @text_bytes, "#{label}: text bytes"
      assert_equal shown.bytesize, @text_bytes, "#{label}: text measure and render"
      written = Jobcompat::Formatter.send(:json_scalar, sample)
      assert_equal JSON.generate(opaque(sample)), written, "#{label}: JSON display"
      assert_equal json_bytes_of_bytes(sample), @json_bytes, "#{label}: JSON bytes"
      assert_equal written.bytesize, @json_bytes, "#{label}: JSON measure and render"
    end
  end

  # T03: text that is not valid in its encoding keeps the opaque measure.
  def test_invalid_text_is_measured_as_its_bytes
    [
      ["invalid UTF-8", "caf\xC3".dup.force_encoding(Encoding::UTF_8)],
      ["invalid Windows-31J lead byte", "\x81".b.force_encoding(Encoding::Windows_31J)],
      ["invalid US-ASCII", "caf\xE9".b.force_encoding(Encoding::US_ASCII)],
      ["invalid EUC-TW", "\xA1".b.force_encoding(Encoding::EUC_TW)]
    ].each do |label, sample|
      refute_predicate sample, :valid_encoding?, label

      shown = Jobcompat::Formatter.safe_line(sample)
      assert_equal text_display_of_bytes(sample).b, shown.b, "#{label}: text display"
      assert_equal shown.bytesize, Jobcompat::Formatter.escaped_bytes(sample), "#{label}: text bytes"
      written = Jobcompat::Formatter.send(:json_scalar, sample)
      assert_equal JSON.generate(opaque(sample)), written, "#{label}: JSON display"
      assert_equal written.bytesize, Jobcompat::Formatter.json_bytes(sample), "#{label}: JSON bytes"
    end
  end

  # T01 T08 T09 T17: text that converts is measured and written exactly as
  # before, in bounded windows, also when a character or an escape sequence
  # crosses a window edge.
  def test_text_that_converts_keeps_its_display_and_its_windowed_measure
    [
      ["ISO-8859-1", "caf\xE9".dup.force_encoding(Encoding::ISO_8859_1)],
      ["ISO-8859-1 across the window edge", ("a" * 4095 + "é").encode(Encoding::ISO_8859_1)],
      ["Windows-31J across the window edge", ("a" * 4095 + "あ").encode(Encoding::Windows_31J)],
      ["UTF-16LE surrogate pair across the window edge", ("a" * 2047 + "😀" + "b" * 100).encode(Encoding::UTF_16LE)],
      ["ISO-2022-JP escape sequences around the window edges", ("a" * 4090 + "あ日本語" + "b" * 4090 + "漢字" + "c" * 100).encode(Encoding::ISO_2022_JP)],
      ["EUC-JP across two window edges", ("a" * 4095 + "あ" + "b" * 4090 + "語" + "c" * 100).encode(Encoding::EUC_JP)],
      ["CESU-8 cut at the window edge", ("a" * 4095 + "€" * 3 + "\n" + "€" + "\n" + "€" + "z" * 4096).encode(Encoding::CESU_8)]
    ].each do |label, sample|
      utf8 = sample.encode(Encoding::UTF_8)
      json_size = JSON.generate(sample).bytesize

      converted = capturing_converted_sizes do
        generated = capturing_generated_sizes { @text_bytes = Jobcompat::Formatter.escaped_bytes(sample) }
        assert_empty generated, "#{label}: text measurement generated JSON"
      end
      assert_empty converted, "#{label}: text measurement converted #{converted.max} bytes in one step"
      assert_equal Jobcompat::Formatter.escaped_bytes(utf8), @text_bytes, "#{label}: text bytes"
      assert_equal Jobcompat::Formatter.safe_line(utf8).b, Jobcompat::Formatter.safe_line(sample).b, "#{label}: text display"
      assert_equal @text_bytes, Jobcompat::Formatter.safe_line(sample).bytesize, "#{label}: text measure and render"

      converted = capturing_converted_sizes do
        generated = capturing_generated_sizes do
          assert_equal json_size, Jobcompat::Formatter.json_bytes(sample), "#{label}: JSON bytes"
        end
        assert_bounded generated, WINDOW + WINDOW_SLACK, "#{label}: JSON measurement"
      end
      # The generator itself converts a window it refuses; that piece is one
      # window, never the whole text.
      assert_bounded converted, WINDOW + WINDOW_SLACK, "#{label}: JSON measurement conversion" unless converted.empty?
      assert_equal JSON.generate(sample).b, Jobcompat::Formatter.send(:json_scalar, sample).b, "#{label}: JSON display"
    end
  end

  # T06 T14: a conversion that fails after several whole windows accounts for
  # the whole text once, from its first byte; no window is counted twice and
  # no prefix is kept or lost.
  def test_a_failure_after_several_windows_accounts_for_the_whole_text_once
    sample = ("a" * 8192).b.force_encoding(Encoding::Windows_31J) + UNMAPPED + ("b" * 10).b.force_encoding(Encoding::Windows_31J)
    assert_operator sample.bytesize, :>, 2 * WINDOW
    windows = (0...sample.bytesize).step(WINDOW).map { |offset| sample.byteslice(offset, WINDOW).bytesize }

    assert_equal [WINDOW, WINDOW, sample.bytesize - 2 * WINDOW], windows
    assert_equal sample.bytesize + 3 * 2, Jobcompat::Formatter.escaped_bytes(sample)
    assert_equal sample.bytesize + 3 * 2, Jobcompat::Formatter.safe_line(sample).bytesize
    assert_equal sample.bytesize + 5 * 2, Jobcompat::Formatter.json_bytes(sample)
    assert_equal sample.bytesize + 5 * 2, Jobcompat::Formatter.send(:json_scalar, sample).bytesize
    assert_equal "a" * 8192 + "\\x81\\xAD" + "b" * 10, Jobcompat::Formatter.safe_line(sample)
  end

  # ---- C. Budget boundaries --------------------------------------------------------

  # T11 T14 T15: the JSON failure with the unconvertible reference fits its
  # measured size, is refused one byte below and falls back once.
  def test_json_failure_with_an_unconvertible_reference_fits_its_measured_size
    with_committed_repository do |directory|
      nominal, stderr, code, = cli(directory, V5_UNMAPPED_REF, "--format", "json", ruby_options: SJIS_OPTIONS)
      assert_equal 2, code
      assert_equal "", stderr
      size = nominal.bytesize

      [0, 1].each do |slack|
        stdout, stderr, code, ledger = cli(directory, V5_UNMAPPED_REF, "--format", "json", ruby_options: SJIS_OPTIONS, cap_bytes: size + slack)
        assert_equal 2, code
        assert_equal "", stderr
        assert_equal nominal.b, stdout.b
        assert_equal [{"format" => "json", "result" => "rendered", "rendered_bytes" => size, "bytes" => size, "entries" => FAILURE_ENTRIES}], ledger
      end

      stdout, stderr, code, ledger, trace = cli(directory, V5_UNMAPPED_REF, "--format", "json", ruby_options: SJIS_OPTIONS, cap_bytes: size - 1, trace: true)
      assert_equal 2, code
      assert_equal "", stderr
      refute_backtrace stderr
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))
      assert_equal "failed", report["status"]
      assert_equal OMITTED, report.dig("comparison", "head", "ref")
      assert_nil report.dig("comparison", "head", "sha")
      assert_equal ["resource_limit"], report["diagnostics"].map { |item| item["category"] }
      assert_equal "Report exceeds the output size limit of #{size - 1} bytes.", report["diagnostics"].first["message"]
      assert_equal ["resource_limit", "rendered"], ledger.map { |record| record["result"] }
      assert_operator ledger.first["bytes"], :<=, size - 1
      assert_equal stdout.bytesize, ledger.last["bytes"]
      # The refused reference was still measured in bounded pieces, to the end.
      assert_measured_in_bounded_pieces trace, V5_UNMAPPED_REF, "JSON report one byte short"
    end
  end

  # T11 T15: the same for the text failure.
  def test_text_failure_with_an_unconvertible_reference_fits_its_measured_size
    with_committed_repository do |directory|
      _stdout, nominal, code, = cli(directory, V5_UNMAPPED_REF, "--format", "text", ruby_options: SJIS_OPTIONS)
      assert_equal 2, code
      size = nominal.bytesize

      [0, 1].each do |slack|
        stdout, stderr, code, ledger = cli(directory, V5_UNMAPPED_REF, "--format", "text", ruby_options: SJIS_OPTIONS, cap_bytes: size + slack)
        assert_equal 2, code
        assert_equal "", stdout
        assert_equal nominal.b, stderr.b
        assert_equal [{"format" => "text", "result" => "rendered", "rendered_bytes" => size, "bytes" => size, "entries" => 1}], ledger
      end

      stdout, stderr, code, ledger, trace = cli(directory, V5_UNMAPPED_REF, "--format", "text", ruby_options: SJIS_OPTIONS, cap_bytes: size - 1, trace: true)
      assert_equal 2, code
      assert_equal "", stdout
      fallback = "resource_limit: Report exceeds the output size limit of #{size - 1} bytes.\n"
      assert_equal fallback.b, stderr.b
      refute_backtrace stderr
      assert_equal [{"format" => "text", "result" => "resource_limit", "bytes" => 0, "entries" => 0},
                    {"format" => "text", "result" => "rendered", "rendered_bytes" => fallback.bytesize, "bytes" => fallback.bytesize, "entries" => 1}],
                   ledger
      assert_measured_in_bounded_pieces trace, V5_UNMAPPED_REF, "text report one byte short"
      assert_empty measure_sizes(trace, "generate"), "text measurement generated JSON"
    end
  end

  # T12 T13 T15: entries are counted exactly; a budget that admits the report
  # but not its last entry, or nothing at all, writes nothing, with exit
  # status 2 and at most two renders.
  def test_entries_are_counted_exactly_and_a_short_budget_writes_nothing
    with_committed_repository do |directory|
      stdout, stderr, code, ledger = cli(directory, V5_UNMAPPED_REF, "--format", "json", ruby_options: SJIS_OPTIONS, cap_entries: FAILURE_ENTRIES)
      assert_equal 2, code
      assert_equal "", stderr
      assert_equal FAILURE_ENTRIES, ledger.last["entries"]
      assert_equal stdout.bytesize, ledger.last["bytes"]

      stdout, stderr, code, ledger = cli(directory, V5_UNMAPPED_REF, "--format", "text", ruby_options: SJIS_OPTIONS, cap_entries: 1)
      assert_equal 2, code
      assert_equal "", stdout
      assert_equal [{"format" => "text", "result" => "rendered", "rendered_bytes" => stderr.bytesize, "bytes" => stderr.bytesize, "entries" => 1}], ledger

      [{cap_entries: FAILURE_ENTRIES - 1}, {cap_entries: 0}, {cap_bytes: 1}].each do |caps|
        ["json", "text"].each do |format|
          next if caps[:cap_entries] && format == "text" # a text failure report has one entry

          stdout, stderr, code, ledger = cli(directory, V5_UNMAPPED_REF, "--format", format, ruby_options: SJIS_OPTIONS, **caps)

          assert_equal 2, code, "#{format} #{caps}"
          assert_equal "", stdout, "#{format} #{caps}"
          assert_equal "", stderr, "#{format} #{caps}"
          assert_equal ["resource_limit", "resource_limit"], ledger.map { |record| record["result"] }, "#{format} #{caps}"
        end
      end
    end
  end

  # ---- D. Identity ----------------------------------------------------------------

  # T16: Git resolves the reference by its original bytes; the SHA is the
  # resolved one, the shown bytes are only the report's display, and nothing
  # hands that display back to Git. The completed report takes the same
  # bounded measure as the failure report.
  def test_a_resolved_reference_with_unconvertible_bytes_keeps_its_identity
    with_unconvertible_branch do |directory, head|
      branch = "br".b.force_encoding(Encoding::Windows_31J) + UNMAPPED + "anch".b.force_encoding(Encoding::Windows_31J)
      assert_predicate branch, :valid_encoding?
      stdout, stderr, code, _ledger, trace = cli(directory, branch, "--format", "json", ruby_options: SJIS_OPTIONS, trace: true)
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 0, code
      assert_equal "", stderr
      refute_backtrace stderr
      assert_equal "completed", report["status"]
      assert_equal head, report.dig("comparison", "head", "sha")
      assert_equal opaque(branch), report.dig("comparison", "head", "ref")
      assert_measured_in_bounded_pieces trace, branch, "completed JSON report"

      stdout, stderr, code, _ledger, trace = cli(directory, branch, "--format", "text", ruby_options: SJIS_OPTIONS, trace: true)

      assert_equal 0, code
      assert_equal "", stderr
      refute_backtrace stderr
      assert_includes stdout.b, " -> #{opaque(branch)} (#{head[0, 7]})".b
      assert_measured_in_bounded_pieces trace, branch, "completed text report"
      assert_empty measure_sizes(trace, "generate"), "text measurement generated JSON"

      # The shown bytes are only a display: handed to Git as they appear, they
      # name no reference.
      stdout, stderr, code, = cli(directory, opaque(branch), "--format", "text", ruby_options: SJIS_OPTIONS)
      assert_equal 2, code
      assert_equal "", stdout
      assert_equal "git_error: Head ref '#{opaque(branch)}' does not resolve to a commit.\n".b, stderr.b
    end
  end

  private

  # Runs `check --base HEAD --head <arguments>` in +directory+: with the
  # ledger preload when a cap is given, with the measurement trace when +trace+
  # is set. Returns stdout, stderr, the exit status, the ledger records and
  # the trace lines.
  def cli(directory, *arguments, env: {}, ruby_options: [], cap_bytes: nil, cap_entries: nil, trace: false)
    Dir.mktmpdir("jobcompat-conversion-") do |scratch|
      preloads = []
      if cap_bytes || cap_entries
        path = File.join(scratch, "capped_output.rb")
        File.write(path, ConversionCappedLedger::LEDGER)
        preloads << path
      end
      if trace
        path = File.join(scratch, "measure_trace.rb")
        File.write(path, ConversionMeasureTrace::TRACE)
        preloads << path
      end
      ledger = File.join(scratch, "ledger.jsonl")
      events = File.join(scratch, "trace.log")
      child_env = {"GIT_OPTIONAL_LOCKS" => "0", "JC_TEST_LEDGER" => ledger, "JC_TRACE" => events,
                   "JC_TEST_CAP_BYTES" => cap_bytes&.to_s, "JC_TEST_CAP_ENTRIES" => cap_entries&.to_s}.merge(env).compact
      options = preloads.flat_map { |preload| ["-r", preload] }
      stdout, stderr, status = Open3.capture3(child_env, RbConfig.ruby, *ruby_options, "-I#{LIB}", *options, EXE, "check", "--base", "HEAD", "--head", *arguments, chdir: directory)
      records = File.exist?(ledger) ? File.readlines(ledger).map { |line| JSON.parse(line) } : []
      lines = File.exist?(events) ? File.readlines(events, chomp: true) : []
      [stdout, stderr, status.exitstatus, records, lines]
    end
  end

  # The environment of the ja_JP.SJIS locale for a child Ruby; a platform
  # without that locale cannot reproduce the C2-V5 counterexample with its
  # original environment and skips the case (the same bytes with `ruby -E`
  # are covered elsewhere).
  def sjis_env
    env = {"LC_ALL" => SJIS_LOCALE, "LANG" => SJIS_LOCALE, "GIT_OPTIONAL_LOCKS" => "0"}
    tag = Open3.capture2(env, RbConfig.ruby, "-e", "print ARGV[0].encoding", UNMAPPED).first
    skip "the #{SJIS_LOCALE} locale is not installed" unless tag == "Windows-31J"

    env
  end

  # A repository with one commit, so that the base reference resolves.
  def with_committed_repository
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      yield directory
    end
  end

  # Yields the repository and the head commit, which is reachable only by a
  # branch name with unconvertible Windows-31J bytes.
  def with_unconvertible_branch
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      head = commit(directory, {"app/export_job.rb" => worker("id, other")})
      # Git reads the reference from packed-refs byte for byte, so no file
      # name outside the file system encoding has to exist.
      File.binwrite(File.join(directory, ".git", "packed-refs"), "#{head} refs/heads/br\x81\xADanch\n".b)
      yield directory, head
    end
  end

  # Every sample of valid text whose conversion to UTF-8 fails, with the error
  # the whole conversion raises.
  def each_unconvertible_sample
    windows31j = ->(bytes) { bytes.b.force_encoding(Encoding::Windows_31J) }
    iso2022 = ->(bytes) { bytes.b.force_encoding(Encoding::ISO_2022_JP) }
    euc_tw = ->(bytes) { bytes.b.force_encoding(Encoding::EUC_TW) }
    [
      ["Windows-31J undefined character at the start", windows31j.call("\x81\xAD" + "a" * 100), Encoding::UndefinedConversionError],
      ["Windows-31J undefined character after two windows", windows31j.call("a" * 8192 + "\x81\xAD" + "b" * 10), Encoding::UndefinedConversionError],
      ["Windows-31J undefined character at the end", windows31j.call("a" * 12_000 + "\x81\xAD"), Encoding::UndefinedConversionError],
      ["Windows-31J undefined character after many windows", ("a" * 4095 + "あ").encode(Encoding::Windows_31J) * 300 + UNMAPPED, Encoding::UndefinedConversionError],
      ["ISO-2022-JP undefined character", iso2022.call("a" * 4095 + "\x1b$B\"z\x1b(B" + "b" * 10), Encoding::UndefinedConversionError],
      ["ISO-2022-JP incomplete escape sequence at the end", iso2022.call("a" * 100 + "\x1b$"), Encoding::InvalidByteSequenceError],
      ["EUC-TW has no converter", euc_tw.call("a" * 4100 + "\xA1\xA1"), Encoding::ConverterNotFoundError],
      ["EUC-TW has no converter, longer than one window", euc_tw.call("a" * 12_000 + "\xA1\xA1"), Encoding::ConverterNotFoundError],
      ["UTF8-DoCoMo character without a UTF-8 mapping, raw bytes pass as UTF-8", "\xEE\x9B\xB1".dup.force_encoding(Encoding::UTF8_DoCoMo), Encoding::UndefinedConversionError]
    ].each { |label, sample, error| yield label, sample, error }
  end

  # Sizes recorded while the formatter measured, of one kind when +kind+ is
  # given.
  def measure_sizes(trace, kind = nil)
    trace.filter_map do |line|
      stage, recorded, size = line.split(" ")
      Integer(size) if stage == "measure" && (kind.nil? || recorded == kind)
    end
  end

  # The text was measured, and nothing the formatter converted or generated
  # while it measured was larger than one bounded piece of it: a conversion is
  # never requested, and a generated string is at most one window of its
  # opaque display.
  def assert_measured_in_bounded_pieces(trace, text, label)
    measured = measure_sizes(trace, "input")
    refute_empty measured, "#{label}: nothing was measured"
    assert_operator measured.max, :>=, text.bytesize, "#{label}: the text was not measured whole"
    assert_empty measure_sizes(trace, "encode"), "#{label}: measurement converted #{measure_sizes(trace, "encode").max} bytes in one step"
    assert_bounded measure_sizes(trace, "generate"), largest_bounded_input(text), label
  end

  def assert_bounded(sizes, limit, label)
    assert_empty sizes.select { |size| size > limit }, "#{label}: measurement built #{sizes.max} bytes in one piece, more than #{limit}"
  end

  # The largest string a bounded measure may hand to JSON.generate for +text+:
  # one window of its opaque display, or one converted window with the
  # character the previous window left open.
  def largest_bounded_input(text)
    opaque_window = text.bytes.each_slice(WINDOW).map { |bytes| bytes.sum { |byte| byte < 0x80 ? 1 : 4 } }.max
    [opaque_window, WINDOW + WINDOW_SLACK].max
  end

  # The approved display of bytes that cannot be read as characters: every
  # byte outside ASCII is `\xNN`, written here independently of the product.
  def opaque(text)
    text.bytes.map { |byte| byte < 0x80 ? byte.chr("ASCII-8BIT") : format("\\x%02X", byte) }.join.b
  end

  # The same display in a text line: ASCII control characters are escaped.
  def text_display_of_bytes(text)
    opaque(text).gsub(/[[:cntrl:]]/) { |character| format("\\x%02X", character.ord) }
  end

  def text_bytes_of_bytes(text)
    text.bytes.count { |byte| byte < 0x20 || byte >= 0x7F } * 4 + text.bytes.count { |byte| byte >= 0x20 && byte < 0x7F }
  end

  # The same display as one JSON string: quotes, backslashes and control
  # characters cost what the generator writes for them.
  def json_bytes_of_bytes(text)
    2 + text.bytes.sum do |byte|
      if byte >= 0x80
        5
      elsif [0x08, 0x09, 0x0A, 0x0C, 0x0D, 0x22, 0x5C].include?(byte)
        2
      elsif byte < 0x20 || byte == 0x7F
        6
      else
        1
      end
    end
  end

  # Collects the sizes of the strings JSON.generate receives while the block
  # runs.
  def capturing_generated_sizes
    Thread.current[:generated_sizes] = []
    yield
    Thread.current[:generated_sizes]
  ensure
    Thread.current[:generated_sizes] = nil
  end

  def capturing_converted_sizes
    Thread.current[:converted_sizes] = []
    yield
    Thread.current[:converted_sizes]
  ensure
    Thread.current[:converted_sizes] = nil
  end

  # No Ruby backtrace: the interpreter prints one for an uncaught exception.
  def refute_backtrace(stderr)
    stderr = stderr.b
    refute_match(/^\tfrom /, stderr)
    refute_match(/:in `/, stderr)
    refute_includes stderr, "Encoding::"
    refute_includes stderr, "JSON::GeneratorError"
    refute_includes stderr, "internal_error"
  end
end
