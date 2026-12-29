# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/jobcompat"
require_relative "../support/temporary_repository"
require_relative "../test_helper" # JsonLayout: the JSON layout oracle shared by the tests

# C2-R5 (C2-R4 ADDITIONAL-OBSERVATION C): argument bytes that Ruby tags
# ASCII-8BIT, because the locale names no character set, are reported as the
# typed failure with exit status 2 when Git cannot resolve them. The report
# shows such bytes as ASCII byte escapes; Git, the resolved SHAs and the
# comparison keep the original bytes. The budget is reduced only inside the
# child process under test; production limits are unchanged.
module OpaqueCappedLedger
  LEDGER = <<~'RUBY'
    require "jobcompat"
    CAP_BYTES = ENV.key?("JC_TEST_CAP_BYTES") ? Integer(ENV.fetch("JC_TEST_CAP_BYTES"), 10) : nil
    CAP_ENTRIES = ENV.key?("JC_TEST_CAP_ENTRIES") ? Integer(ENV.fetch("JC_TEST_CAP_ENTRIES"), 10) : nil
    module OpaqueCappedOutput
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
    Jobcompat::Formatter.singleton_class.prepend(OpaqueCappedOutput)
  RUBY
end

class CliOpaqueByteBoundaryTest < Minitest::Test
  include TemporaryRepository

  ROOT = File.expand_path("../..", __dir__)
  LIB = File.join(ROOT, "lib")
  EXE = File.join(ROOT, "exe/jobcompat")
  # Under these locales Ruby tags argument bytes outside ASCII as ASCII-8BIT.
  OPAQUE_LOCALES = ["C", "POSIX"].freeze
  # UTF-8 locale candidates, most specific first; `utf8_env` keeps the first one a child Ruby confirms.
  UTF8_LOCALES = ["en_US.UTF-8", "C.UTF-8", "C.utf8"].freeze
  # The C2-R4 counterexample: bytes of a reference that is not in any repository.
  OPAQUE_REF = "missing-caf\xE9".b.freeze
  SHOWN_REF = "missing-caf\\xE9"
  GIT_REPORT = "git_error: Head ref 'missing-caf\\xE9' does not resolve to a commit.\n"
  INTERNAL_REPORT = "internal_error: Internal analysis error.\n"
  OMITTED = "[reference omitted: output limit]"
  FAILURE_ENTRIES = 25

  # ---- A. Observation C: the typed failure, real child processes -------------------

  OPAQUE_LOCALES.each do |locale|
    define_method("test_unreadable_reference_bytes_are_a_typed_text_failure_under_#{locale}_locale") do
      with_repository do |directory|
        commit(directory, {"app/export_job.rb" => worker("id")})
        stdout, stderr, code = child(directory, opaque_env(locale), "--base", "HEAD", "--head", OPAQUE_REF, "--format", "text")

        assert_equal 2, code
        assert_equal "", stdout
        assert_equal GIT_REPORT.b, stderr.b
        assert_equal [GIT_REPORT], stderr.dup.force_encoding(Encoding::UTF_8).lines
        refute_backtrace(stderr)
      end
    end

    define_method("test_unreadable_reference_bytes_are_a_complete_json_failure_under_#{locale}_locale") do
      with_repository do |directory|
        commit(directory, {"app/export_job.rb" => worker("id")})
        stdout, stderr, code = child(directory, opaque_env(locale), "--base", "HEAD", "--head", OPAQUE_REF, "--format", "json")

        assert_equal 2, code
        assert_equal "", stderr
        refute_backtrace(stderr)
        stdout = stdout.dup.force_encoding(Encoding::UTF_8)
        report = JSON.parse(stdout)
        assert_equal 3, report["schema_version"]
        assert_equal "failed", report["status"]
        assert_equal SHOWN_REF, report.dig("comparison", "head", "ref")
        assert_nil report.dig("comparison", "head", "sha")
        assert_equal [{"category" => "git_error", "message" => "Head ref '#{SHOWN_REF}' does not resolve to a commit.", "location" => nil}],
          report["diagnostics"]
        assert_equal [], report["findings"]
        assert_equal JsonLayout.pretty_json(report) + "\n", stdout
      end
    end
  end

  # Git resolves the reference by its original bytes; the SHA is the resolved
  # one, the shown bytes are only the report's display, and nothing hands that
  # display back to Git.
  def test_git_keeps_the_original_bytes_while_the_report_shows_their_escape
    with_branched_repository do |directory, base, head|
      env = opaque_env("C")
      stdout, stderr, code = child(directory, env, "--base", base, "--head", "caf\xE9".b, "--format", "json")
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 0, code
      assert_equal "", stderr
      assert_equal "completed", report["status"]
      assert_equal head, report.dig("comparison", "head", "sha")
      assert_equal "caf\\xE9", report.dig("comparison", "head", "ref")

      stdout, stderr, code = child(directory, env, "--base", base, "--head", "caf\xE9".b, "--format", "text")

      assert_equal 0, code
      assert_equal "", stderr
      assert_includes stdout, "Comparing #{base} (#{base[0, 7]}) -> caf\\xE9 (#{head[0, 7]})"

      # The shown bytes are only a display: handed to Git as they appear, they
      # name no reference.
      stdout, stderr, code = child(directory, env, "--base", base, "--head", "caf\\xE9", "--format", "text")

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal "git_error: Head ref 'caf\\xE9' does not resolve to a commit.\n".b, stderr.b
    end
  end

  # Bytes that happen to be UTF-8 are not read as UTF-8: the locale did not
  # say so, and no other encoding is guessed either.
  def test_bytes_are_not_read_as_any_character_set
    with_branched_repository do |directory, base, head|
      stdout, stderr, code = child(directory, opaque_env("C"), "--base", base, "--head", "caf\xC3\xA9".b, "--format", "json")
      report = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 0, code
      assert_equal "", stderr
      assert_equal head, report.dig("comparison", "head", "sha")
      assert_equal "caf\\xC3\\xA9", report.dig("comparison", "head", "ref")
    end
  end

  def test_valid_latin1_bytes_are_still_converted_to_utf8
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      latin1 = "missing-caf\xE9".dup.force_encoding(Encoding::ISO_8859_1)
      stdout, stderr, code = child(directory, latin1_env, "--base", "HEAD", "--head", latin1, "--format", "text")

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal "git_error: Head ref 'missing-café' does not resolve to a commit.\n".b, stderr.b
      refute_backtrace(stderr)
    end
  end

  # ---- B. display and identity ------------------------------------------------------

  def test_bytes_that_are_not_characters_are_shown_as_ascii_byte_escapes
    shown = {
      "\xE9".b => "\\xE9",
      "caf\xE9".b => "caf\\xE9",
      "caf\xC3\xA9".b => "caf\\xC3\\xA9",
      "a\x00\xE9\t\n\x7Fz\"\\\x80\xFF".b => "a\\x00\\xE9\\x09\\x0A\\x7Fz\"\\\\x80\\xFF",
      "caf\xE9".dup.force_encoding("US-ASCII") => "caf\\xE9",
      "caf\xC3".dup.force_encoding(Encoding::UTF_8) => "caf\\xC3",
      "\x81".dup.force_encoding("Windows-31J") => "\\x81",
      "caf\xE9".dup.force_encoding("UTF-7") => "caf\\xE9",
      "caf".b => "caf",
      "plain ascii" => "plain ascii"
    }

    shown.each do |text, display|
      assert_equal display.b, Jobcompat::Formatter.safe_line(text).b, text.inspect
      assert_equal display.bytesize, Jobcompat::Formatter.escaped_bytes(text), text.inspect
      assert_equal JSON.generate(json_display(text)).bytesize, Jobcompat::Formatter.json_bytes(text), text.inspect
    end
  end

  def test_valid_text_keeps_its_display
    kept = {
      "plain ascii" => "plain ascii",
      "café 日本語" => "café 日本語",
      "a\tb\n".dup.force_encoding(Encoding::ISO_8859_1) => "a\\x09b\\x0A",
      "caf\xE9".dup.force_encoding(Encoding::ISO_8859_1) => "café",
      "\u202E" => "\\u{202E}"
    }

    kept.each do |text, display|
      assert_equal display.b, Jobcompat::Formatter.safe_line(text).b, text.inspect
      assert_equal display.bytesize, Jobcompat::Formatter.escaped_bytes(text), text.inspect
    end
    assert_equal 7, Jobcompat::Formatter.json_bytes("caf\xE9".dup.force_encoding(Encoding::ISO_8859_1))
    assert_equal 17, Jobcompat::Formatter.json_bytes("café 日本語")
    assert_equal "café", JSON.parse(Jobcompat::Formatter.json({ref: "caf\xE9".dup.force_encoding(Encoding::ISO_8859_1)}))["ref"]
  end

  def test_reports_of_opaque_bytes_are_measured_exactly
    envelope = {
      schema_version: 3, tool: {name: "jobcompat", version: Jobcompat::VERSION}, status: "failed",
      comparison: {deployment_model: "rolling", base: {ref: "HEAD", sha: "1" * 40}, head: {ref: "caf\xE9".b, sha: nil}},
      configuration: {path: nil}, findings: [], suppressions: [], workers: [],
      diagnostics: [{category: "git_error", message: "Head ref 'caf\xE9' does not resolve to a commit.".b, location: nil}],
      summary: nil
    }
    json = Jobcompat::Formatter.json(envelope)
    text = Jobcompat::Formatter.text(envelope)

    assert_equal "caf\\xE9", JSON.parse(json).dig("comparison", "head", "ref")
    assert_equal "Head ref 'caf\\xE9' does not resolve to a commit.", JSON.parse(json).dig("diagnostics", 0, "message")
    assert_equal "git_error: Head ref 'caf\\xE9' does not resolve to a commit.\n", text
    [[json, "json"], [text, "text"]].each do |report, format|
      assert_equal report, Jobcompat::Formatter.public_send(format, envelope, budget: Jobcompat::Budget.new(output_bytes: report.bytesize))
      error = assert_raises(Jobcompat::Error) do
        Jobcompat::Formatter.public_send(format, envelope, budget: Jobcompat::Budget.new(output_bytes: report.bytesize - 1))
      end

      assert_equal "resource_limit", error.category
    end
  end

  # Measuring does not run the generator on binary text and rendering never
  # passes it: the generator would warn on stderr.
  def test_measuring_and_rendering_opaque_bytes_write_no_warning
    script = 'require "jobcompat"; Jobcompat::Formatter.json_bytes("caf\xC3\xA9".b); ' \
             '$stderr.print Jobcompat::Formatter.json({ref: "caf\xC3\xA9".b})'
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", script)

    assert_equal true, status.success?
    assert_equal "", out
    assert_equal "{\n  \"ref\": \"caf\\\\xC3\\\\xA9\"\n}\n", err
  end

  # Valid text keeps its converted display when its windowed conversion fails
  # (Ruby's windowed conversion of CESU-8 text loses a character at a window
  # boundary): it is then measured as it is rendered, through the whole
  # conversion, in both formats.
  def test_valid_text_whose_windows_do_not_convert_is_measured_as_it_is_rendered
    window = Jobcompat::Formatter::CONVERTED_WINDOW
    [0x00E9, 0x20AC, 0x1F600].each do |code_point|
      text = code_point.chr(Encoding::UTF_8)
      [1, 3, 5].each do |short|
        sample = ("a" * (window - short) + text * 3 + "\n" + text).encode(Encoding::CESU_8)
        shown = "a" * (window - short) + text * 3 + "\\x0A" + text
        label = format("U+%04X short=%d", code_point, short)

        assert_equal JSON.generate(sample).bytesize, Jobcompat::Formatter.json_bytes(sample), label
        assert_equal JSON.parse(JSON.generate(sample)), JSON.parse(Jobcompat::Formatter.json({ref: sample}))["ref"], label
        assert_equal shown, Jobcompat::Formatter.safe_line(sample), label
        assert_equal shown.bytesize, Jobcompat::Formatter.escaped_bytes(sample), label
      end
    end
  end

  # ---- C. output budget boundaries --------------------------------------------------

  def test_opaque_text_failure_fits_its_measured_size_and_falls_back_one_byte_below
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      env = opaque_env("C")
      size = GIT_REPORT.bytesize
      [size, size + 1].each do |cap|
        stdout, stderr, code, ledger = capped_child(directory, env, "--base", "HEAD", "--head", OPAQUE_REF, "--format", "text", cap_bytes: cap)

        assert_equal 2, code
        assert_equal "", stdout
        assert_equal GIT_REPORT.b, stderr.b
        assert_equal [{"format" => "text", "result" => "rendered", "rendered_bytes" => size, "bytes" => size, "entries" => 1}], ledger
      end

      stdout, stderr, code, ledger = capped_child(directory, env, "--base", "HEAD", "--head", OPAQUE_REF, "--format", "text", cap_bytes: size - 1)
      fallback = "resource_limit: Report exceeds the output size limit of #{size - 1} bytes.\n"

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal fallback.b, stderr.b
      refute_backtrace(stderr)
      assert_equal [
        {"format" => "text", "result" => "resource_limit", "bytes" => 0, "entries" => 0},
        {"format" => "text", "result" => "rendered", "rendered_bytes" => fallback.bytesize, "bytes" => fallback.bytesize, "entries" => 1}
      ], ledger

      stdout, stderr, code, ledger = capped_child(directory, env, "--base", "HEAD", "--head", OPAQUE_REF, "--format", "text", cap_entries: 1)

      assert_equal 2, code
      assert_equal GIT_REPORT.b, stderr.b
      assert_equal [1], ledger.map { |record| record["entries"] }
    end
  end

  def test_opaque_json_failure_fits_its_measured_size_and_falls_back_one_byte_below
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      env = opaque_env("C")
      args = ["--base", "HEAD", "--head", OPAQUE_REF, "--format", "json"]
      nominal, stderr, code, ledger = capped_child(directory, env, *args, cap_bytes: 16_777_216)

      assert_equal 2, code
      assert_equal "", stderr
      size = nominal.bytesize
      [size, size + 1].each do |cap|
        stdout, stderr, code, ledger = capped_child(directory, env, *args, cap_bytes: cap)

        assert_equal 2, code
        assert_equal "", stderr
        assert_equal nominal, stdout
        assert_equal [{"format" => "json", "result" => "rendered", "rendered_bytes" => size, "bytes" => size, "entries" => FAILURE_ENTRIES}], ledger
      end

      stdout, stderr, code, ledger = capped_child(directory, env, *args, cap_bytes: size - 1)
      fallback = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 2, code
      assert_equal "", stderr
      refute_backtrace(stderr)
      assert_equal "failed", fallback["status"]
      assert_equal SHOWN_REF, fallback.dig("comparison", "head", "ref")
      assert_equal ["resource_limit"], fallback["diagnostics"].map { |item| item["category"] }
      assert_equal "Report exceeds the output size limit of #{size - 1} bytes.", fallback.dig("diagnostics", 0, "message")
      assert_equal 2, ledger.size
      assert_equal ["resource_limit", "rendered"], ledger.map { |record| record["result"] }
      assert_equal stdout.bytesize, ledger[1]["bytes"]

      stdout, stderr, code, ledger = capped_child(directory, env, *args, cap_entries: FAILURE_ENTRIES)

      assert_equal nominal, stdout
      assert_equal [FAILURE_ENTRIES], ledger.map { |record| record["entries"] }

      # The bounded report needs as many entries as the report it replaces, so
      # one entry fewer leaves nothing to write.
      stdout, stderr, code, ledger = capped_child(directory, env, *args, cap_entries: FAILURE_ENTRIES - 1)

      assert_equal 2, code
      assert_equal "", stdout
      assert_equal "", stderr
      assert_equal ["resource_limit", "resource_limit"], ledger.map { |record| record["result"] }
    end
  end

  def test_opaque_reports_below_the_minimum_render_nothing_with_exit_status_2
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      env = opaque_env("C")
      [{format: "text", cap_bytes: 1}, {format: "text", cap_bytes: GIT_REPORT.bytesize - 14}, {format: "text", cap_entries: 0},
       {format: "json", cap_bytes: 1}, {format: "json", cap_entries: 0}].each do |case_|
        stdout, stderr, code, ledger = capped_child(directory, env, "--base", "HEAD", "--head", OPAQUE_REF, "--format", case_[:format],
          cap_bytes: case_[:cap_bytes], cap_entries: case_[:cap_entries])

        assert_equal 2, code, case_.inspect
        assert_equal "", stdout, case_.inspect
        assert_equal "", stderr, case_.inspect
        assert_equal ["resource_limit", "resource_limit"], ledger.map { |record| record["result"] }, case_.inspect
      end
    end
  end

  # A long reference is shown in full in the normal report. The bounded report
  # replaces it by the fixed omission marker, decided on its original size
  # before any display bytes are built.
  def test_long_opaque_reference_is_bounded_by_the_fixed_omission_marker
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      env = opaque_env("C")
      long = "a" * 299 + "\xE9".b
      args = ["--base", "HEAD", "--head", long.b, "--format", "json"]
      nominal, stderr, code = child(directory, env, *args)

      assert_equal 2, code
      assert_equal "", stderr
      assert_equal "a" * 299 + "\\xE9", JSON.parse(nominal.dup.force_encoding(Encoding::UTF_8)).dig("comparison", "head", "ref")

      stdout, stderr, code, = capped_child(directory, env, *args, cap_bytes: nominal.bytesize - 1)
      bounded = JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8))

      assert_equal 2, code
      assert_equal "", stderr
      assert_equal OMITTED, bounded.dig("comparison", "head", "ref")
      assert_equal "HEAD", bounded.dig("comparison", "base", "ref")
      assert_equal true, stdout.bytesize < nominal.bytesize

      kept = "a" * 255 + "\xE9".b
      args = ["--base", "HEAD", "--head", kept.b, "--format", "json"]
      nominal, = child(directory, env, *args)
      stdout, stderr, code, = capped_child(directory, env, *args, cap_bytes: nominal.bytesize - 1)

      assert_equal 2, code
      assert_equal "a" * 255 + "\\xE9", JSON.parse(stdout.dup.force_encoding(Encoding::UTF_8)).dig("comparison", "head", "ref")
    end
  end

  # ---- D. previous closure: invalid UTF-8 is still rejected before any report ------

  def test_invalid_utf8_argument_is_still_rejected_before_any_report
    with_repository do |directory|
      commit(directory, {"app/export_job.rb" => worker("id")})
      ["text", "json"].each do |format|
        stdout, stderr, code = child(directory, utf8_env, "--base", "HEAD", "--head", "missing-caf\xE9".b, "--format", format)

        assert_equal 2, code, format
        assert_equal "", stdout, format
        assert_equal INTERNAL_REPORT.b, stderr.b, format
        refute_ruby_backtrace(stderr)
      end
    end
  end

  # The UTF-8 locale the previous test needs is discovered, not assumed: the
  # platform is asked which candidate gives a child Ruby UTF-8.

  def test_utf8_locale_discovery_keeps_the_first_candidate_a_child_ruby_confirms
    env = utf8_env
    locale = env.fetch("LC_ALL")
    assert_includes UTF8_LOCALES, locale
    assert_equal "UTF-8", external_encoding(env)
    UTF8_LOCALES.each do |candidate|
      break if candidate == locale

      refute_equal "UTF-8", external_encoding(locale_env(candidate)), "#{candidate} is installed and should have been kept first"
    end
  end

  def test_utf8_locale_discovery_skips_when_no_candidate_gives_a_child_ruby_utf8
    missing = ["xx_YY.UTF-8", "xx_YY.utf8"]
    error = assert_raises(Minitest::Skip) { utf8_env(missing) }
    assert_equal "no UTF-8 locale (#{missing.join(", ")}) is installed", error.message
  end

  private

  def locale_env(locale)
    {"LC_ALL" => locale, "LANG" => locale, "GIT_OPTIONAL_LOCKS" => "0"}
  end

  # A locale that names no character set makes Ruby tag argument bytes
  # outside ASCII as ASCII-8BIT. A platform without that behaviour cannot
  # reproduce the C2-R4 counterexample and skips these cases.
  def opaque_env(locale)
    env = locale_env(locale)
    tag = Open3.capture2(env, RbConfig.ruby, "-e", "print ARGV[0].encoding", "caf\xE9".b).first
    skip "the #{locale} locale does not tag argument bytes ASCII-8BIT" unless tag == "ASCII-8BIT"

    env
  end

  # Environment of a UTF-8 locale for a child Ruby: the first installed
  # candidate whose Ruby reports UTF-8 as its external encoding. A locale
  # name that is not installed silently falls back to the C locale, so every
  # candidate is verified through the child before it is used.
  def utf8_env(candidates = UTF8_LOCALES)
    candidates.each do |locale|
      env = locale_env(locale)
      return env if external_encoding(env) == "UTF-8"
    end
    skip "no UTF-8 locale (#{candidates.join(", ")}) is installed"
  end

  # The external encoding a child Ruby reports under +env+.
  def external_encoding(env)
    Open3.capture2(env, RbConfig.ruby, "-e", "print Encoding.default_external").first
  end

  def latin1_env
    env = locale_env("en_US.ISO8859-1")
    external = Open3.capture2(env, RbConfig.ruby, "-e", "print Encoding.default_external").first
    skip "the en_US.ISO8859-1 locale is not installed" unless external == "ISO-8859-1"

    env
  end

  def child(directory, env, *arguments)
    stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-I#{LIB}", EXE, "check", *arguments, chdir: directory)
    [stdout, stderr, status.exitstatus]
  end

  def capped_child(directory, env, *arguments, cap_bytes: nil, cap_entries: nil)
    Dir.mktmpdir("jobcompat-cap-") do |scratch|
      ledger = File.join(scratch, "ledger.jsonl")
      preload = File.join(scratch, "capped_output.rb")
      File.write(preload, OpaqueCappedLedger::LEDGER)
      env = env.merge("JC_TEST_CAP_BYTES" => cap_bytes&.to_s, "JC_TEST_CAP_ENTRIES" => cap_entries&.to_s, "JC_TEST_LEDGER" => ledger).compact
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-I#{LIB}", "-r", preload, EXE, "check", *arguments, chdir: directory)
      records = File.exist?(ledger) ? File.readlines(ledger).map { |line| JSON.parse(line) } : []
      [stdout, stderr, status.exitstatus, records]
    end
  end

  # Yields the repository, the base commit and the head commit, each reachable
  # by two branch names with the same last character: one named with ISO-8859-1
  # bytes, one with UTF-8 bytes.
  def with_branched_repository
    with_repository do |directory|
      base = commit(directory, {"app/export_job.rb" => worker("id")})
      head = commit(directory, {"app/export_job.rb" => worker("id, other")})
      # Git reads both references from packed-refs byte for byte, so no file
      # name outside the file system encoding has to exist.
      File.binwrite(File.join(directory, ".git", "packed-refs"), "#{head} refs/heads/caf\xE9\n".b + "#{head} refs/heads/caf\xC3\xA9\n".b)
      yield directory, base, head
    end
  end

  # No Ruby backtrace: the interpreter prints one for an uncaught exception.
  def refute_ruby_backtrace(stderr)
    stderr = stderr.b
    refute_match(/^\tfrom /, stderr)
    refute_match(/:in `/, stderr)
  end

  # The JSON report keeps its own escapes for ASCII control bytes; bytes
  # outside ASCII are written as `\xNN` before the generator escapes them.
  def json_display(text)
    text.bytes.map { |byte| byte < 0x80 ? byte.chr("ASCII-8BIT") : format("\\x%02X", byte) }.join.b
  end

  def refute_backtrace(stderr)
    stderr = stderr.b
    refute_ruby_backtrace(stderr)
    refute_includes stderr, "Encoding::CompatibilityError"
    refute_includes stderr, "JSON::GeneratorError"
    refute_includes stderr, "warning: JSON.generate"
    refute_includes stderr, "internal_error"
  end
end
