# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/temporary_repository"
require "timeout"

class GateTest < Minitest::Test
  include TemporaryRepository

  OTHER = "# fixture\n"
  IGNORE = "version: 1\nignore:\n  - rule: JC005\n    worker: ExportJob\n    reason: rollout gated\n"
  CONFLICT = "--gate cannot be combined with --config"

  def rules(data)
    data["findings"].map { |item| [item["rule_id"], item["worker"]] }
  end

  def base_and_head(dir, base_files = {}, head_files = {})
    base = commit(dir, {"app/other.rb" => OTHER}.merge(base_files))
    head = commit(dir, {"app/export_job.rb" => worker + "ExportJob.perform_async(1)\n"}.merge(head_files))
    [base, head]
  end

  def policy_lines(text)
    text.lines.select { |line| line.start_with?("Policy:") }
  end

  def test_head_commit_config_cannot_suppress_findings
    with_repository do |dir|
      base, = base_and_head(dir)
      commit(dir, ".jobcompat.yml" => IGNORE)
      data, error, code = json_check(dir, base)
      assert_equal 1, code, error
      assert_equal [["JC005", "ExportJob"]], rules(data)
      assert_equal [], data["suppressions"]
      assert_nil data["configuration"]["path"]
      gate, error, gate_code = json_check(dir, base, "--gate")
      assert_equal 1, gate_code, error
      assert_equal rules(data), rules(gate)
      text, = check(dir, base, "--gate")
      assert_equal ["Policy: built-in defaults (.jobcompat.yml absent at #{base})\n"], policy_lines(text)
    end
  end

  def test_head_commit_scan_changes_cannot_hide_findings
    with_repository do |dir|
      base, = base_and_head(dir)
      commit(dir, ".jobcompat.yml" => "version: 1\nscan:\n  exclude:\n    - app/**\n")
      [base].product([[], ["--gate"]]).each do |(_, options)|
        data, error, code = json_check(dir, base, *options)
        assert_equal 1, code, error
        assert_equal [["JC005", "ExportJob"]], rules(data)
        assert_equal 2, data["summary"]["files_scanned"]["head"]
      end
      commit(dir, ".jobcompat.yml" => "version: 1\nscan:\n  include:\n    - docs/**/*.rb\n")
      data, error, code = json_check(dir, base, "--gate")
      assert_equal 1, code, error
      assert_equal [["JC005", "ExportJob"]], rules(data)
    end
  end

  def test_head_commit_config_cannot_hide_parse_errors
    with_repository do |dir|
      base, = base_and_head(dir)
      commit(dir, "app/broken.rb" => "def broken(\n", ".jobcompat.yml" => "version: 1\nscan:\n  exclude:\n    - app/**\n")
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      assert_equal "failed", data["status"]
      assert_equal ["parse_error"], data["diagnostics"].map { |item| item["category"] }.uniq
      assert_equal ["app/broken.rb"], data["diagnostics"].map { |item| item["location"]["path"] }.uniq
    end
  end

  def test_worktree_config_is_never_a_policy_source
    with_repository do |dir|
      base, = base_and_head(dir)
      File.write(File.join(dir, ".jobcompat.yml"), IGNORE)
      data, error, code = json_check(dir, base)
      assert_equal 1, code, error
      assert_equal 0, data["summary"]["suppressed"]
      assert_nil data["configuration"]["path"]
    end
  end

  def test_worktree_config_is_not_even_opened
    with_repository do |dir|
      base, = base_and_head(dir)
      fifo = File.join(dir, ".jobcompat.yml")
      File.mkfifo(fifo)
      _, _, status = Timeout.timeout(15) { check(dir, base) }
      assert_equal 1, status.exitstatus
      File.unlink(fifo)
      File.write(fifo, IGNORE)
      File.chmod(0, fifo)
      _, _, status = Timeout.timeout(15) { check(dir, base) }
      assert_equal 1, status.exitstatus
    end
  end

  def test_gate_rejects_config_before_any_git_operation
    with_repository do |dir|
      base, = base_and_head(dir)
      data, error, code = json_check(dir, base, "--gate", "--config", "policy.yml")
      assert_equal 2, code, error
      assert_empty error
      assert_equal "failed", data["status"]
      assert_equal ["config_error"], data["diagnostics"].map { |item| item["category"] }
      assert_equal [CONFLICT], data["diagnostics"].map { |item| item["message"] }
      assert_nil data["comparison"]["base"]["sha"]
    end
    Dir.mktmpdir do |outside|
      data, error, code = json_check(outside, "HEAD", "--gate", "--config", "policy.yml")
      assert_equal 2, code, error
      assert_equal [CONFLICT], data["diagnostics"].map { |item| item["message"] }
    end
  end

  def test_base_policy_ignores_an_invalid_head_config
    with_repository do |dir|
      base, = base_and_head(dir, {".jobcompat.yml" => IGNORE}, {".jobcompat.yml" => "version: 2\n"})
      data, error, code = json_check(dir, base)
      assert_equal 0, code, error
      assert_equal [], data["diagnostics"]
      assert_equal [{"rule_id" => "JC005", "worker" => "ExportJob", "reason" => "rollout gated", "finding_count" => 1}], data["suppressions"]
      assert_equal "git:#{base}:.jobcompat.yml", data["configuration"]["path"]
      text, = check(dir, base, "--gate")
      assert_equal ["Policy: git:#{base}:.jobcompat.yml\n"], policy_lines(text)
      plain, = check(dir, base)
      assert_empty policy_lines(plain)
    end
  end

  def test_absent_base_policy_uses_builtin_defaults
    with_repository do |dir|
      base, = base_and_head(dir, {}, {".jobcompat.yml" => IGNORE})
      data, error, code = json_check(dir, base, "--gate")
      assert_equal 1, code, error
      assert_equal [], data["suppressions"]
      assert_nil data["configuration"]["path"]
      text, = check(dir, base, "--gate")
      assert_equal ["Policy: built-in defaults (.jobcompat.yml absent at #{base})\n"], policy_lines(text)
    end
  end

  def test_base_policy_must_be_a_regular_file
    with_repository do |dir|
      File.symlink("/etc/hosts", File.join(dir, ".jobcompat.yml"))
      base, = base_and_head(dir)
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      assert_equal "failed", data["status"]
      assert_equal ["config_error"], data["diagnostics"].map { |item| item["category"] }
      assert_equal ["Base commit configuration is not a regular file: .jobcompat.yml"], data["diagnostics"].map { |item| item["message"] }
    end
  end

  def test_base_policy_size_limit
    with_repository do |dir|
      base, = base_and_head(dir, {".jobcompat.yml" => "#" * 1_048_576 + "\n"})
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      assert_equal ["resource_limit"], data["diagnostics"].map { |item| item["category"] }
      assert_equal ["Configuration exceeds the size limit of 1048576 bytes."], data["diagnostics"].map { |item| item["message"] }
      assert_equal base, data["comparison"]["base"]["sha"]
    end
    with_repository do |dir|
      padding = "#" * (1_048_576 - "version: 1\n".bytesize - 1) + "\n"
      base, = base_and_head(dir, {".jobcompat.yml" => "version: 1\n" + padding})
      data, error, code = json_check(dir, base)
      assert_equal 1, code, error
      assert_equal "git:#{base}:.jobcompat.yml", data["configuration"]["path"]
    end
  end

  def test_base_policy_is_validated
    with_repository do |dir|
      base, = base_and_head(dir, {".jobcompat.yml" => "version: 1\nMARKER_KEY_NAME: 1\n"})
      data, error, code = json_check(dir, base)
      assert_equal 2, code, error
      assert_equal ["config has unknown keys (1)"], data["diagnostics"].map { |item| item["message"] }
    end
  end

  def test_gate_output_is_deterministic_and_shows_one_provenance_line
    with_repository do |dir|
      base, = base_and_head(dir, {".jobcompat.yml" => IGNORE})
      json_runs = Array.new(2) { check(dir, base, "--gate", "--format", "json").first }
      text_runs = Array.new(2) { check(dir, base, "--gate").first }
      assert_equal json_runs.first, json_runs.last
      assert_equal text_runs.first, text_runs.last
      assert_equal ["Policy: git:#{base}:.jobcompat.yml\n"], policy_lines(text_runs.first)
      assert_equal base, JSON.parse(json_runs.first)["comparison"]["base"]["sha"]
    end
  end

  def test_explicit_config_outside_the_checkout_still_wins_locally
    with_repository do |dir|
      base, = base_and_head(dir)
      Dir.mktmpdir do |outside|
        path = File.join(outside, "policy.yml")
        File.write(path, IGNORE)
        data, error, code = json_check(dir, base, "--config", path)
        assert_equal 0, code, error
        assert_equal 1, data["suppressions"].length
        assert_equal path, data["configuration"]["path"]
        text, = check(dir, base, "--config", path)
        assert_empty policy_lines(text)
      end
    end
  end

  def test_replace_refs_do_not_change_the_base_policy
    with_repository do |dir|
      base, head = base_and_head(dir, {".jobcompat.yml" => IGNORE})
      other = git(dir, "commit-tree", "#{head}^{tree}", "-m", "replacement")
      git(dir, "replace", "--force", base, other)
      data, error, code = json_check(dir, base, "--gate")
      assert_equal 0, code, error
      assert_equal 1, data["suppressions"].length
      assert_equal "git:#{base}:.jobcompat.yml", data["configuration"]["path"]
      assert_equal base, data["comparison"]["base"]["sha"]
    ensure
      git(dir, "--no-replace-objects", "replace", "-d", base) if base
    end
  end
end
