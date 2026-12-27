# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/jobcompat"
require_relative "../support/temporary_repository"

# C2-R4 (C2-V3 ADDITIONAL-OBSERVATION A): a valid non-UTF-8 reference that
# fails to resolve in Git is reported as the typed text failure on stderr with
# exit status 2, inside the existing output budget. The budget is reduced only
# inside the child process under test; production limits are unchanged.
module CappedOutputLedger
  LEDGER = <<~'RUBY'
    require "jobcompat"
    CAP_BYTES = ENV.key?("JC_TEST_CAP_BYTES") ? Integer(ENV.fetch("JC_TEST_CAP_BYTES"), 10) : nil
    CAP_ENTRIES = ENV.key?("JC_TEST_CAP_ENTRIES") ? Integer(ENV.fetch("JC_TEST_CAP_ENTRIES"), 10) : nil
    module CappedOutputLedger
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
    Jobcompat::Formatter.singleton_class.prepend(CappedOutputLedger)
  RUBY
end

class CliTextEncodingBoundaryTest < Minitest::Test
  include TemporaryRepository

  ROOT = File.expand_path("../..", __dir__)
  LIB = File.join(ROOT, "lib")
  EXE = File.join(ROOT, "exe/jobcompat")
  LATIN1 = "en_US.ISO8859-1"
  UTF8 = "en_US.UTF-8"
  # The C2-V3 counterexample: valid ISO-8859-1, not a reference of any repository.
  LATIN1_REF = "v3-check-missing-caf\xE9".dup.force_encoding(Encoding::ISO_8859_1).freeze
  GIT_REPORT = "git_error: Head ref 'v3-check-missing-café' does not resolve to a commit.\n"

  # ---- A. the original text failure ------------------------------------------------

  def test_valid_latin1_reference_failure_is_a_typed_text_report_with_exit_status_2
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      stdout, stderr, code = child(directory, latin1_env, "--base", "HEAD", "--head", LATIN1_REF, "--format", "text")

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal GIT_REPORT.b, stderr.b
      assert_equal [GIT_REPORT], stderr.dup.force_encoding(Encoding::UTF_8).lines
      refute_backtrace stderr
    end
  end

  def test_valid_latin1_reference_failure_does_not_depend_on_the_shell_locale
    # `-E ISO-8859-1` tags argv and Git output exactly as the ISO-8859-1 locale does.
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      stdout, stderr, code = child(directory, {"GIT_OPTIONAL_LOCKS" => "0"}, "--base", "HEAD", "--head", LATIN1_REF,
                                   "--format", "text", ruby_options: ["-E", "ISO-8859-1"])

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal GIT_REPORT.b, stderr.b
      refute_backtrace stderr
    end
  end

  def test_json_failure_with_the_same_latin1_reference_is_unchanged
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      stdout, stderr, code = child(directory, latin1_env, "--base", "HEAD", "--head", LATIN1_REF, "--format", "json")

      assert_equal 2, code
      assert_equal "", stderr
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))
      assert_equal "failed", report["status"]
      assert_equal ["git_error"], report["diagnostics"].map { |item| item["category"] }
      assert_equal "Head ref 'v3-check-missing-café' does not resolve to a commit.", report["diagnostics"].first["message"]
    end
  end

  # ---- B. text encoding compatibility ---------------------------------------------

  def test_safe_line_and_escaped_bytes_convert_valid_non_utf8_text_to_utf8
    samples = {
      "plain ascii" => "plain ascii",
      "café 日本語" => "café 日本語",
      latin1("caf\xE9") => "café",
      latin1("a\xE0\xFFz") => "aàÿz",
      latin1("caf\xC3\xA9") => "cafÃ©",
      encoded("Windows-31J", "caf\xC3\xA9") => "cafﾃｩ",
      encoded("Windows-31J", "\x93\xFA\x96\x7B") => "日本",
      encoded("EUC-JP", "\xA4\xA2") => "あ",
      encoded("ISO-2022-JP", "\x1B$B\x24\x22\x1B(B") => "あ",
      encoded("UTF-16LE", "a\x00\xE9\x00b\x00") => "aéb"
    }
    samples.each do |line, text|
      rendered = Jobcompat::Formatter.safe_line(line)
      assert_equal text, rendered, line.inspect
      assert_equal Encoding::UTF_8, rendered.encoding, line.inspect
      assert_equal text.bytesize, Jobcompat::Formatter.escaped_bytes(line), line.inspect
      assert_equal text.bytesize, rendered.bytesize, line.inspect
    end
  end

  def test_converted_text_keeps_the_control_and_format_escape_rules
    samples = {
      latin1("line\nbreak\ttab\r\x00\x1F") => "line\\x0Abreak\\x09tab\\x0D\\x00\\x1F",
      latin1("del\x7F") => "del\\x7F",
      latin1("c1:\x80\x9F") => "c1:\\x80\\x9F",
      latin1("soft\xADhyphen") => "soft\\xADhyphen",
      latin1("caf\xE9\n") => "café\\x0A",
      latin1("quote \" slash \\ brace {}") => "quote \" slash \\ brace {}",
      encoded("Windows-31J", "\x81\x50\x81\x51\n") => "￣＿\\x0A",
      encoded("UTF-16LE", "a\x00\t\x00\xE9\x00\r\x00") => "a\\x09é\\x0D"
    }
    samples.each do |line, text|
      assert_equal text, Jobcompat::Formatter.safe_line(line), line.inspect
      assert_equal text.bytesize, Jobcompat::Formatter.escaped_bytes(line), line.inspect
    end
    # UTF-8 text keeps the same rules.
    {"\u200B" => "\\u{200B}", "\u202E" => "\\u{202E}", "\uFEFF" => "\\u{FEFF}", "a\eb\n" => "a\\x1Bb\\x0A"}.each do |line, text|
      assert_equal text, Jobcompat::Formatter.safe_line(line), line.inspect
      assert_equal text.bytesize, Jobcompat::Formatter.escaped_bytes(line), line.inspect
    end
  end

  def test_text_report_with_several_variable_metadata_lines_is_utf8_and_measured_exactly
    failed = {
      status: "failed",
      diagnostics: [
        {category: "git_error", message: "Head ref '#{latin1("caf\xE9")}' does not resolve to a commit.", location: nil},
        {category: "config_error", message: "#{encoded("Windows-31J", "config/\x8A\xC7\x97\x9D.yml")}: invalid configuration", location: nil},
        {category: "parse_error", message: "app/sample.rb:1: expected an expression", location: nil}
      ]
    }
    expected = "git_error: Head ref 'café' does not resolve to a commit.\n" \
               "config_error: config/管理.yml: invalid configuration\n" \
               "parse_error: app/sample.rb:1: expected an expression\n"
    report = Jobcompat::Formatter.text(failed)
    assert_equal expected, report
    assert_equal Encoding::UTF_8, report.encoding
    assert_equal expected.b, Jobcompat::Formatter.text(failed, budget: Jobcompat::Budget.new(output_bytes: expected.bytesize)).b
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Formatter.text(failed, budget: Jobcompat::Budget.new(output_bytes: expected.bytesize - 1))
    end
    assert_equal "resource_limit", error.category
    assert_equal "Report exceeds the output size limit of #{expected.bytesize - 1} bytes.", error.message
    assert_equal expected.b, Jobcompat::Formatter.text(failed, budget: Jobcompat::Budget.new(output_entries: 3)).b
    error = assert_raises(Jobcompat::Error) do
      Jobcompat::Formatter.text(failed, budget: Jobcompat::Budget.new(output_entries: 2))
    end
    assert_equal "Report exceeds the output entry limit of 2.", error.message
  end

  def test_conversion_window_boundaries_measure_the_rendered_bytes
    window = Jobcompat::Formatter::CONVERTED_WINDOW
    [window - 1, window, window + 1, 2 * window - 1, 2 * window, 2 * window + 1].each do |edge|
      lines = [
        latin1("a" * (edge - 1) + "\x80" + "\xE9" * 10),                          # C1 control right before the edge
        latin1("a" * edge + "\xAD" + "\xE9" * 10),                                # soft hyphen right after the edge
        encoded("Windows-31J", "a" * (edge - 1) + "\x83\x49" * 10),               # double-byte character straddling the edge
        encoded("ISO-2022-JP", "a" * (edge - 1) + "\x1B$B" + "\x24\x22" * 10 + "\x1B(B"), # escape sequence straddling the edge
        encoded("UTF-16LE", "a\x00" * (edge / 2) + "\xE9\x00" * 10 + "\x0A\x00"),
        encoded("UTF-16LE", "a\x00" * (edge / 2 + 1) + "\xE9\x00" * 10 + "\x0A\x00")
      ]
      lines.each do |line|
        assert_equal reference_bytes(line), Jobcompat::Formatter.escaped_bytes(line), [edge, line.encoding.name].inspect
        assert_equal reference_bytes(line), Jobcompat::Formatter.safe_line(line).bytesize, [edge, line.encoding.name].inspect
      end
    end
  end

  # Bytes that cannot be read as a character are shown as `\xNN`, whether
  # the text is binary, a dummy encoding, or invalid in a real one; ASCII
  # bytes keep their display.
  def test_text_that_cannot_be_read_as_characters_is_shown_as_ascii_byte_escapes
    {
      "\xE9".b => "\\xE9",
      encoded("UTF-7", "caf\xE9") => "caf\\xE9",
      "caf\xC3".dup.force_encoding(Encoding::UTF_8) => "caf\\xC3",
      encoded("Windows-31J", "\x81") => "\\x81",
      encoded("US-ASCII", "caf\xE9") => "caf\\xE9"
    }.each do |line, shown|
      assert_equal shown.b, Jobcompat::Formatter.safe_line(line).b, line.inspect
      assert_equal shown.bytesize, Jobcompat::Formatter.escaped_bytes(line), line.inspect
    end
  end

  # ---- C. text output budget boundaries --------------------------------------------

  def test_latin1_text_failure_fits_its_measured_size_and_falls_back_one_byte_below
    env = latin1_env
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      arguments = ["--base", "HEAD", "--head", LATIN1_REF, "--format", "text"]
      [GIT_REPORT.bytesize, GIT_REPORT.bytesize + 1].each do |cap|
        stdout, stderr, code, ledger = capped_child(directory, env, *arguments, cap_bytes: cap)
        assert_equal 2, code
        assert_equal "", stdout
        assert_equal GIT_REPORT.b, stderr.b
        assert_equal [{"format" => "text", "result" => "rendered", "rendered_bytes" => GIT_REPORT.bytesize, "bytes" => GIT_REPORT.bytesize,
                       "entries" => 1}], ledger
      end
      stdout, stderr, code, ledger = capped_child(directory, env, *arguments, cap_bytes: GIT_REPORT.bytesize - 1)
      assert_equal 2, code
      assert_equal "", stdout
      fallback = "resource_limit: Report exceeds the output size limit of #{GIT_REPORT.bytesize - 1} bytes.\n"
      assert_equal fallback.b, stderr.b
      assert_equal [{"format" => "text", "result" => "resource_limit", "bytes" => 0, "entries" => 0},
                    {"format" => "text", "result" => "rendered", "rendered_bytes" => fallback.bytesize, "bytes" => fallback.bytesize, "entries" => 1}],
                   ledger
      refute_backtrace stderr
    end
  end

  def test_latin1_text_failure_below_the_minimum_renders_nothing_with_exit_status_2
    env = latin1_env
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      arguments = ["--base", "HEAD", "--head", LATIN1_REF, "--format", "text"]
      [{cap_bytes: 1}, {cap_bytes: GIT_REPORT.bytesize - 14}, {cap_entries: 0}].each do |cap|
        stdout, stderr, code, ledger = capped_child(directory, env, *arguments, **cap)
        assert_equal 2, code, cap.inspect
        assert_equal "", stdout, cap.inspect
        assert_equal "", stderr, cap.inspect
        assert_equal ["resource_limit", "resource_limit"], ledger.map { |record| record["result"] }, cap.inspect
      end
    end
  end

  # Skips, with its reason, only where the ISO-8859-1 locale is not installed;
  # the locale-independent variant below covers the same report there.
  def test_completed_text_report_with_a_latin1_reference_renders_like_the_utf8_control
    with_branched_repository do |directory, base, utf8_branch, latin1_branch|
      control, control_stderr, control_code = child(directory, locale_env(UTF8), "--base", base, "--head", utf8_branch, "--format", "text")
      stdout, stderr, code = child(directory, latin1_env, "--base", base, "--head", latin1_branch, "--format", "text")
      assert_completed_text_report_like_the_utf8_control(control, control_stderr, control_code, base, stdout, stderr, code)
    end
  end

  # The same completed report where no ISO-8859-1 locale exists: each child Ruby
  # is told its external encoding instead of relying on the shell locale, so
  # the argument bytes are Latin-1 text and the control UTF-8 text on any
  # platform, with or without those locales.
  def test_completed_text_report_with_a_latin1_reference_does_not_depend_on_the_shell_locale
    with_branched_repository do |directory, base, utf8_branch, latin1_branch|
      control, control_stderr, control_code = child(directory, locale_env(UTF8), "--base", base, "--head", utf8_branch, "--format", "text", ruby_options: ["-E", "UTF-8"])
      stdout, stderr, code = child(directory, locale_env(UTF8), "--base", base, "--head", latin1_branch, "--format", "text", ruby_options: ["-E", "ISO-8859-1"])
      assert_completed_text_report_like_the_utf8_control(control, control_stderr, control_code, base, stdout, stderr, code)
    end
  end

  def test_completed_text_report_with_a_latin1_reference_is_bounded_by_its_measured_size
    env = latin1_env
    with_branched_repository do |directory, base, _utf8_branch, latin1_branch|
      report, stderr, code = child(directory, env, "--base", base, "--head", latin1_branch, "--format", "text")
      assert_equal 0, code
      assert_equal "", stderr
      size = report.bytesize
      entries = report.lines.count
      arguments = ["--base", base, "--head", latin1_branch, "--format", "text"]
      [size, size + 1].each do |cap|
        stdout, stderr, code, ledger = capped_child(directory, env, *arguments, cap_bytes: cap)
        assert_equal 0, code
        assert_equal "", stderr
        assert_equal report.b, stdout.b
        assert_equal [{"format" => "text", "result" => "rendered", "rendered_bytes" => size, "bytes" => size, "entries" => entries}], ledger
      end
      stdout, stderr, code, ledger = capped_child(directory, env, *arguments, cap_bytes: size - 1)
      assert_equal 2, code
      assert_equal "", stdout
      fallback = "resource_limit: Report exceeds the output size limit of #{size - 1} bytes.\n"
      assert_equal fallback.b, stderr.b
      assert_equal [{"format" => "text", "result" => "resource_limit", "bytes" => admitted_bytes(report, size - 1), "entries" => admitted_entries(report, size - 1)},
                    {"format" => "text", "result" => "rendered", "rendered_bytes" => fallback.bytesize, "bytes" => fallback.bytesize, "entries" => 1}],
                   ledger
      refute_backtrace stderr
    end
  end

  private

  def latin1(text)
    text.dup.force_encoding(Encoding::ISO_8859_1)
  end

  def encoded(name, bytes)
    bytes.dup.force_encoding(Encoding.find(name))
  end

  # The documented text rule applied to the UTF-8 text of a line: every control
  # or format character is replaced by its `\xNN` or `\u{...}` escape.
  def reference_bytes(line)
    text = line.encoding == Encoding::UTF_8 || line.ascii_only? ? line : line.encode(Encoding::UTF_8)
    text.gsub(/[[:cntrl:]\p{Cf}]/) { |character| character.ord <= 0xFF ? format("\\x%02X", character.ord) : format("\\u{%04X}", character.ord) }.bytesize
  end

  def locale_env(locale)
    {"LC_ALL" => locale, "LANG" => locale, "GIT_OPTIONAL_LOCKS" => "0"}
  end

  # The ISO-8859-1 locale reproduces the C2-V3 counterexample. A platform
  # without it cannot tag argv as ISO-8859-1 and skips the locale-bound cases.
  def assert_completed_text_report_like_the_utf8_control(control, control_stderr, control_code, base, stdout, stderr, code)
    assert_equal 0, control_code
    assert_equal "", control_stderr
    assert_equal 0, code
    assert_equal "", stderr
    assert_equal control.b, stdout.b
    report = stdout.dup.force_encoding(Encoding::UTF_8)
    assert_match(/^Comparing #{base} \([0-9a-f]{7}\) -> caf\xC3\xA9 \([0-9a-f]{7}\)\n/, report)
    refute_backtrace stderr
  end

  def latin1_env
    env = locale_env(LATIN1)
    external = Open3.capture2(env, RbConfig.ruby, "-e", "print Encoding.default_external").first
    skip "the #{LATIN1} locale is not installed" unless external == "ISO-8859-1"
    env
  end

  def child(directory, env, *arguments, ruby_options: [])
    stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, *ruby_options, "-I#{LIB}", EXE, "check", *arguments, chdir: directory)
    [stdout, stderr, status.exitstatus]
  end

  def capped_child(directory, env, *arguments, cap_bytes: nil, cap_entries: nil)
    Dir.mktmpdir("jobcompat-cap-") do |scratch|
      ledger = File.join(scratch, "ledger.jsonl")
      preload = File.join(scratch, "capped_output.rb")
      File.write(preload, CappedOutputLedger::LEDGER)
      env = env.merge("JC_TEST_CAP_BYTES" => cap_bytes&.to_s, "JC_TEST_CAP_ENTRIES" => cap_entries&.to_s, "JC_TEST_LEDGER" => ledger).compact
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-I#{LIB}", "-r", preload, EXE, "check", *arguments, chdir: directory)
      records = File.exist?(ledger) ? File.readlines(ledger).map { |line| JSON.parse(line) } : []
      [stdout, stderr, status.exitstatus, records]
    end
  end

  # Yields the repository, the base commit and two branches with the same
  # last character: one named with UTF-8 bytes, one with ISO-8859-1 bytes.
  def with_branched_repository
    with_repository do |directory|
      base = commit(directory, {"app/export_job.rb" => worker("id")})
      head = commit(directory, {"app/export_job.rb" => worker("id, other")})
      # Git reads both references from packed-refs byte for byte, so no file
      # name outside the file system encoding has to exist.
      utf8_branch = "caf\xC3\xA9"
      latin1_branch = "caf\xE9".b.force_encoding(Encoding::ISO_8859_1)
      File.binwrite(File.join(directory, ".git", "packed-refs"),
                    "#{head} refs/heads/#{utf8_branch}\n".b + "#{head} refs/heads/#{latin1_branch}\n".b)
      yield directory, base, utf8_branch, latin1_branch
    end
  end

  def refute_backtrace(stderr)
    stderr = stderr.b
    refute_includes stderr, "Encoding::CompatibilityError"
    refute_includes stderr, "internal_error"
    refute_match(/^\tfrom /, stderr)
    refute_match(/:in `/, stderr)
  end

  # Bytes and entries a text report has charged when the next line would
  # exceed +cap+; a line is charged with its own bytes including the newline.
  def admitted_bytes(report, cap)
    used = 0
    report.lines.each do |line|
      break if used + line.bytesize > cap

      used += line.bytesize
    end
    used
  end

  def admitted_entries(report, cap)
    used = 0
    admitted = 0
    report.lines.each do |line|
      break if used + line.bytesize > cap

      used += line.bytesize
      admitted += 1
    end
    admitted
  end
end
