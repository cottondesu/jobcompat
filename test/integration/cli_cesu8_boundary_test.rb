# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/jobcompat"
require_relative "../support/temporary_repository"

# C2-R7 (C2-V4 MAJOR E-7): a converter may lose a character that a fixed
# window cuts in two, so valid CESU-8 text whose windows did not convert is
# measured again through one converter fed whole characters, one bounded
# batch at a time. Measurement never converts or generates the whole scalar
# before the budget admits it, and still accounts for exactly the bytes that
# are written. The budget is reduced only inside the child process under
# test; production limits are unchanged.
module Cesu8CappedLedger
  LEDGER = <<~'RUBY'
    require "jobcompat"
    CAP_BYTES = ENV.key?("JC_TEST_CAP_BYTES") ? Integer(ENV.fetch("JC_TEST_CAP_BYTES"), 10) : nil
    CAP_ENTRIES = ENV.key?("JC_TEST_CAP_ENTRIES") ? Integer(ENV.fetch("JC_TEST_CAP_ENTRIES"), 10) : nil
    module Cesu8CappedOutput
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
    Jobcompat::Formatter.singleton_class.prepend(Cesu8CappedOutput)
  RUBY
end

# Records, while the formatter measures, every string handed to JSON.generate
# and every whole-string conversion. The sizes show whether measurement built
# a copy of the whole scalar before the budget admitted it.
module Cesu8MeasureTrace
  TRACE = <<~'RUBY'
    require "jobcompat"
    module MeasureTrace
      def json_bytes(value)
        Thread.current[:measuring] = true
        super
      ensure
        Thread.current[:measuring] = false
      end

      def escaped_bytes(line)
        Thread.current[:measuring] = true
        super
      ensure
        Thread.current[:measuring] = false
      end
    end
    Jobcompat::Formatter.singleton_class.prepend(MeasureTrace)

    module GenerateTrace
      def generate(object, *arguments)
        record(object) if Thread.current[:measuring] && object.is_a?(String)
        super
      end

      private

      def record(text)
        return if Thread.current[:recording]

        Thread.current[:recording] = true
        File.open(ENV.fetch("JC_TRACE"), "a") { |io| io.puts "generate #{text.bytesize}" }
        Thread.current[:recording] = false
      end
    end
    JSON.singleton_class.prepend(GenerateTrace)

    module EncodeTrace
      def encode(*arguments)
        File.open(ENV.fetch("JC_TRACE"), "a") { |io| io.puts "encode #{bytesize}" } if Thread.current[:measuring]
        super
      end
    end
    String.prepend(EncodeTrace)
  RUBY
end

# Sizes of the strings JSON.generate receives while a test collects them.
module GeneratedStringSizes
  def generate(object, *arguments)
    Thread.current[:generated_sizes] << object.bytesize if object.is_a?(String) && Thread.current[:generated_sizes]
    super
  end
end
JSON.singleton_class.prepend(GeneratedStringSizes)

# Sizes of the strings String#encode receives while a test collects them.
module ConvertedStringSizes
  def encode(*arguments)
    Thread.current[:converted_sizes] << bytesize if Thread.current[:converted_sizes]
    super
  end
end
String.prepend(ConvertedStringSizes)

class CliCesu8BoundaryTest < Minitest::Test
  include TemporaryRepository

  ROOT = File.expand_path("../..", __dir__)
  LIB = File.join(ROOT, "lib")
  EXE = File.join(ROOT, "exe/jobcompat")
  WINDOW = Jobcompat::Formatter::CONVERTED_WINDOW
  # The C2-V4 counterexample: a scalar of 8,208 bytes whose first window ends
  # inside a character.
  REF = ("a" * 4095 + "€" * 3 + "\n" + "€" + "\n" + "€" + "z" * 4096).encode(Encoding::CESU_8).freeze
  # The same reference in a text report: the line starts with the 21 bytes
  # "git_error: Head ref '", so the character sits 21 bytes earlier to land on
  # the first window edge of the text line. C2-V4 named this fallback too.
  TEXT_REF = ("a" * 4074 + "€" * 3 + "\n" + "€" + "\n" + "€" + "z" * 4096).encode(Encoding::CESU_8).freeze
  TEXT_LINE = "git_error: Head ref '#{TEXT_REF}' does not resolve to a commit.".freeze
  # Characters that cross a window edge in two, three and six bytes.
  EDGE_CHARACTERS = ["€", "表", "あ", "\u{10400}", "😀", "\u0080", "\u0800", "\u07FF"].freeze
  # A child Ruby is told its external encoding instead of relying on a locale.
  CESU8_OPTIONS = ["-E", "CESU-8"].freeze
  FAILURE_ENTRIES = 25
  OMITTED = "[reference omitted: output limit]"
  # A converted window is at most a few bytes longer than the window: the
  # character the previous window left open completes in it.
  WINDOW_SLACK = 8

  # ---- A. The C2-V4 counterexample, real child processes --------------------------

  def test_the_original_counterexample_is_measured_in_batches_before_it_is_admitted
    with_committed_repository do |directory|
      stdout, stderr, code, _ledger, trace = cli(directory, REF, "--format", "json", ruby_options: CESU8_OPTIONS, trace: true)

      assert_equal 2, code
      assert_equal "", stderr
      refute_backtrace stderr
      assert_cut_at_first_window_edge REF
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))
      assert_equal 3, report["schema_version"]
      assert_equal "failed", report["status"]
      assert_equal ["git_error"], report["diagnostics"].map { |item| item["category"] }
      assert_equal "Head ref '#{utf8(REF)}' does not resolve to a commit.", report["diagnostics"].first["message"]
      assert_equal utf8(REF), report.dig("comparison", "head", "ref")
      assert_nil report.dig("comparison", "head", "sha")
      refute_includes stdout.b, "\\x"
      refute_includes stdout.b, "\\u"
      assert_measured_in_batches trace
    end
  end

  def test_the_text_counterexample_is_measured_in_batches_before_it_is_admitted
    with_committed_repository do |directory|
      stdout, stderr, code, _ledger, trace = cli(directory, TEXT_REF, "--format", "text", ruby_options: CESU8_OPTIONS, trace: true)

      assert_equal 2, code
      assert_equal "", stdout
      refute_backtrace stderr
      assert_cut_at_first_window_edge TEXT_LINE
      shown = utf8(TEXT_REF).gsub("\n") { "\\x0A" }
      assert_equal "git_error: Head ref '#{shown}' does not resolve to a commit.\n".b, stderr.b
      # The text measure converts whole-character batches through its
      # converter; it calls neither JSON.generate nor String#encode.
      assert_empty trace.grep(/^generate /)
      assert_empty trace.grep(/^encode /)
      assert_measured_in_batches trace
    end
  end

  def test_the_text_fallback_converts_whole_characters_in_bounded_batches
    line = TEXT_LINE
    assert_cut_at_first_window_edge line
    converted = capturing_converted_sizes { Jobcompat::Formatter.escaped_bytes(line) }

    assert_equal Jobcompat::Formatter.safe_line(line).bytesize, Jobcompat::Formatter.escaped_bytes(line)
    # The same line already in UTF-8 is measured by the plain scan.
    assert_equal Jobcompat::Formatter.escaped_bytes(utf8(line)), Jobcompat::Formatter.escaped_bytes(line)
    assert_empty converted, "text measure converted #{converted.max} bytes in one step"
  end

  # ---- B. Exact accounting at every kind of boundary ------------------------------

  def test_measures_equal_whole_generation_at_every_window_edge
    EDGE_CHARACTERS.each do |character|
      8.times do |k|
        sample = cesu8("a" * (WINDOW - k) + character * 3 + "\n" + character + "\n" + character + "z" * WINDOW)
        assert_whole_generation sample, "U+#{character.ord.to_s(16)} at window - #{k}"
      end
    end
  end

  def test_surrogate_pairs_and_json_escapes_crossing_window_edges_lose_nothing
    [WINDOW - 6, WINDOW - 3, WINDOW - 1, WINDOW, WINDOW + 1, 2 * WINDOW - 3, 2 * WINDOW - 1, 2 * WINDOW, 2 * WINDOW + 1].each do |offset|
      assert_whole_generation cesu8("a" * offset + "😀é" + "b" * WINDOW), "surrogate pair at #{offset}"
      assert_whole_generation cesu8("a" * offset + "\"é\\\\\t\n" + "z" * WINDOW), "JSON escapes at #{offset}"
    end
    assert_whole_generation cesu8(("a" * 4000 + "é😀z\n") * 12), "windows that cut no character"
    assert_whole_generation cesu8("a" * (WINDOW - 1) + "é" + "z"), "a window edge after the text"
  end

  def test_many_windows_are_measured_through_bounded_batches
    sample = cesu8(("a" * (WINDOW - 1) + "é") * 300)
    whole = JSON.generate(sample)
    generated = capturing_generated_sizes do
      assert_equal whole.bytesize, Jobcompat::Formatter.json_bytes(sample)
    end

    assert_bounded_batch generated, sample.bytesize, "many windows"
    assert_equal Jobcompat::Formatter.safe_line(sample).bytesize, Jobcompat::Formatter.escaped_bytes(sample)
  end

  # ---- C. Budget boundaries --------------------------------------------------------

  def test_cesu8_json_failure_fits_its_measured_size_and_falls_back_one_byte_below
    with_committed_repository do |directory|
      nominal, stderr, code, = cli(directory, REF, "--format", "json", ruby_options: CESU8_OPTIONS)
      assert_equal 2, code
      assert_equal "", stderr
      size = nominal.bytesize

      [0, 1].each do |slack|
        stdout, stderr, code, ledger = cli(directory, REF, "--format", "json", ruby_options: CESU8_OPTIONS, cap_bytes: size + slack)
        assert_equal 2, code
        assert_equal "", stderr
        assert_equal nominal.b, stdout.b
        assert_equal [{"format" => "json", "result" => "rendered", "rendered_bytes" => size, "bytes" => size, "entries" => FAILURE_ENTRIES}], ledger
      end

      stdout, stderr, code, ledger, trace = cli(directory, REF, "--format", "json", ruby_options: CESU8_OPTIONS, cap_bytes: size - 1, trace: true)
      assert_equal 2, code
      assert_equal "", stderr
      refute_backtrace stderr
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))
      assert_equal "failed", report["status"]
      assert_equal OMITTED, report.dig("comparison", "head", "ref")
      assert_equal ["resource_limit"], report["diagnostics"].map { |item| item["category"] }
      assert_equal "Report exceeds the output size limit of #{size - 1} bytes.", report["diagnostics"].first["message"]
      assert_equal ["resource_limit", "rendered"], ledger.map { |record| record["result"] }
      assert_operator ledger.first["bytes"], :<=, size - 1
      assert_equal stdout.bytesize, ledger.last["bytes"]
      # The refused scalar was still measured in bounded batches, to the end.
      assert_measured_in_batches trace
    end
  end

  def test_cesu8_text_failure_fits_its_measured_size_and_falls_back_one_byte_below
    with_committed_repository do |directory|
      _stdout, nominal, code, = cli(directory, TEXT_REF, "--format", "text", ruby_options: CESU8_OPTIONS)
      assert_equal 2, code
      size = nominal.bytesize

      [0, 1].each do |slack|
        stdout, stderr, code, ledger = cli(directory, TEXT_REF, "--format", "text", ruby_options: CESU8_OPTIONS, cap_bytes: size + slack)
        assert_equal 2, code
        assert_equal "", stdout
        assert_equal nominal.b, stderr.b
        assert_equal [{"format" => "text", "result" => "rendered", "rendered_bytes" => size, "bytes" => size, "entries" => 1}], ledger
      end

      stdout, stderr, code, ledger, trace = cli(directory, TEXT_REF, "--format", "text", ruby_options: CESU8_OPTIONS, cap_bytes: size - 1, trace: true)
      assert_equal 2, code
      assert_equal "", stdout
      fallback = "resource_limit: Report exceeds the output size limit of #{size - 1} bytes.\n"
      assert_equal fallback.b, stderr.b
      assert_equal [{"format" => "text", "result" => "resource_limit", "bytes" => 0, "entries" => 0},
                    {"format" => "text", "result" => "rendered", "rendered_bytes" => fallback.bytesize, "bytes" => fallback.bytesize, "entries" => 1}],
                   ledger
      refute_backtrace stderr
      # The refused line was still measured in bounded batches, to the end.
      assert_empty trace.grep(/^generate /)
      assert_empty trace.grep(/^encode /)
      assert_measured_in_batches trace
    end
  end

  def test_cesu8_failures_below_the_minimum_render_nothing_with_exit_status_2
    with_committed_repository do |directory|
      [{cap_bytes: 1}, {cap_entries: 0}].each do |caps|
        ["json", "text"].each do |format|
          reference = format == "json" ? REF : TEXT_REF
          stdout, stderr, code, ledger, trace = cli(directory, reference, "--format", format, ruby_options: CESU8_OPTIONS, trace: true, **caps)

          assert_equal 2, code
          assert_equal "", stdout
          assert_equal "", stderr
          refute_backtrace stderr
          assert_equal ["resource_limit", "resource_limit"], ledger.map { |record| record["result"] }
          # Even a budget that admits nothing is refused after a bounded measure.
          assert_measured_in_batches trace
        end
      end
    end
  end

  private

  # Runs `check --base HEAD --head <arguments>` in +directory+: with the ledger
  # preload when a cap is given, with the measurement trace when +trace+ is
  # set. Returns stdout, stderr, the exit status, the ledger records and the
  # trace lines.
  def cli(directory, *arguments, ruby_options: [], cap_bytes: nil, cap_entries: nil, trace: false)
    Dir.mktmpdir("jobcompat-cesu8-") do |scratch|
      preloads = []
      if cap_bytes || cap_entries
        path = File.join(scratch, "capped_output.rb")
        File.write(path, Cesu8CappedLedger::LEDGER)
        preloads << path
      end
      if trace
        path = File.join(scratch, "measure_trace.rb")
        File.write(path, Cesu8MeasureTrace::TRACE)
        preloads << path
      end
      ledger = File.join(scratch, "ledger.jsonl")
      events = File.join(scratch, "trace.log")
      env = {"GIT_OPTIONAL_LOCKS" => "0", "JC_TEST_LEDGER" => ledger, "JC_TRACE" => events,
             "JC_TEST_CAP_BYTES" => cap_bytes&.to_s, "JC_TEST_CAP_ENTRIES" => cap_entries&.to_s}.compact
      options = preloads.flat_map { |preload| ["-r", preload] }
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, *ruby_options, "-I#{LIB}", *options, EXE, "check", "--base", "HEAD", "--head", *arguments, chdir: directory)
      records = File.exist?(ledger) ? File.readlines(ledger).map { |line| JSON.parse(line) } : []
      lines = File.exist?(events) ? File.readlines(events, chomp: true) : []
      [stdout, stderr, status.exitstatus, records, lines]
    end
  end

  # A repository with one commit, so that the base reference resolves.
  def with_committed_repository
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      yield directory
    end
  end

  # No string the formatter generated or converted while measuring was larger
  # than a window (and the character a window left open); the text measure
  # calls neither JSON.generate nor String#encode at all.
  def assert_measured_in_batches(trace)
    sizes = trace.map { |line| Integer(line.split(" ").last) }
    assert_empty sizes.select { |size| size > WINDOW + WINDOW_SLACK }, "measurement built #{sizes.max} bytes before admission"
  end

  # No string generated while measuring is larger than a window (and the
  # character a window left open), nor the whole sample once it spans windows.
  def assert_bounded_batch(sizes, sample_bytes, label)
    refute_empty sizes, label
    assert_operator sizes.max, :<=, WINDOW + WINDOW_SLACK, "largest generated string, #{label}"
    assert_operator sizes.max, :<, sample_bytes, "the whole sample was generated, #{label}" if sample_bytes > WINDOW + WINDOW_SLACK
  end

  def cesu8(text)
    text.encode(Encoding::CESU_8)
  end

  def utf8(text)
    text.encode(Encoding::UTF_8)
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

  # The first window of +text+ ends between the lead byte and the rest of one
  # character, so the fixed-window conversion loses it and the measure takes
  # the fallback.
  def assert_cut_at_first_window_edge(text)
    lead, continuation = text.byteslice(WINDOW - 1, 2).bytes
    assert_operator lead, :>=, 0xC0, "no lead byte on the first window edge"
    assert_equal 0x80, continuation & 0xC0, "no continuation byte after the first window edge"
  end

  # +sample+ is valid CESU-8. Its measures equal what whole generation
  # writes, character for character, and no string as large as the sample is
  # generated while it is measured.
  def assert_whole_generation(sample, label)
    whole = JSON.generate(sample)
    generated = capturing_generated_sizes do
      assert_equal whole.bytesize, Jobcompat::Formatter.json_bytes(sample), "JSON bytes, #{label}"
    end
    assert_bounded_batch generated, sample.bytesize, label
    assert_equal utf8(sample), JSON.parse(whole), "JSON text, #{label}"
    shown = Jobcompat::Formatter.safe_line(sample)
    escaped = utf8(sample).gsub(/[[:cntrl:]\p{Cf}]/) { |character| format("\\x%02X", character.ord) }
    assert_equal escaped, shown, "text, #{label}"
    assert_equal shown.bytesize, Jobcompat::Formatter.escaped_bytes(sample), "text bytes, #{label}"
  end

  def refute_backtrace(stderr)
    stderr = stderr.b
    refute_match(/^\tfrom /, stderr)
    refute_match(/:in `/, stderr)
    refute_includes stderr, "Encoding::"
    refute_includes stderr, "JSON::GeneratorError"
    refute_includes stderr, "internal_error"
  end
end
