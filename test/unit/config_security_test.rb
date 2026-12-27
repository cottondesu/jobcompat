# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/temporary_repository"
require "stringio"
require "timeout"

class ConfigSecurityTest < Minitest::Test
  include TemporaryRepository

  VALID = "version: 1\nscan:\n  exclude: []\n"
  IGNORE = "version: 1\nignore:\n  - rule: JC003\n    worker: ExportJob\n    reason: x\n"

  def load_explicit(path, **limits)
    Jobcompat::Config.load(repository: nil, base_sha: nil, explicit: path, invocation_dir: Dir.pwd, budget: Jobcompat::Budget.new(**limits))
  end

  def from_source(source, **limits)
    Jobcompat::Config.from_source(source, "policy.yml", budget: Jobcompat::Budget.new(**limits))
  end

  def assert_rejected(message)
    error = assert_raises(Jobcompat::Error) { yield }
    assert_equal message, error.message
    error
  end

  def limit(source, **limits)
    error = assert_raises(Jobcompat::Error) { from_source(source, **limits) }
    assert_equal "resource_limit", error.category
    error.message
  end

  def test_explicit_root_policy_keeps_the_legacy_display_path
    with_repository do |dir|
      repository = Jobcompat::GitRepository.new(dir)
      policy = File.join(dir, ".jobcompat.yml")
      File.write(policy, VALID)
      config = Jobcompat::Config.load(repository: repository, base_sha: "0" * 40, explicit: policy, budget: Jobcompat::Budget.new)
      assert_equal ".jobcompat.yml", config.display_path
      other = File.join(dir, "custom.yml")
      File.write(other, VALID)
      config = Jobcompat::Config.load(repository: repository, base_sha: "0" * 40, explicit: other, budget: Jobcompat::Budget.new)
      assert_equal File.expand_path(other), config.display_path
    end
  end

  def test_explicit_config_symlinks_are_rejected_regardless_of_target
    Dir.mktmpdir do |outside|
      Dir.mktmpdir do |root|
        real = File.join(root, "real.yml")
        File.write(real, VALID)
        external = File.join(outside, "external.yml")
        File.write(external, IGNORE)
        File.symlink("real.yml", File.join(root, "internal.yml"))
        File.symlink(external, File.join(root, "external-link.yml"))
        File.symlink("internal.yml", File.join(root, "two-hop.yml"))
        File.symlink("missing.yml", File.join(root, "dangling.yml"))
        %w[internal.yml external-link.yml two-hop.yml dangling.yml].each do |name|
          path = File.join(root, name)
          error = assert_rejected("Config file is not a readable file: #{path}") { load_explicit(path) }
          assert_equal "config_error", error.category
        end
        assert_equal [], load_explicit(real).ignore
      end
    end
  end

  def test_explicit_config_must_be_a_regular_file
    Dir.mktmpdir do |root|
      directory = File.join(root, "dir.yml")
      Dir.mkdir(directory)
      fifo = File.join(root, "fifo.yml")
      File.mkfifo(fifo)
      [directory, fifo, File.join(root, "missing.yml")].each do |path|
        Timeout.timeout(5) { assert_rejected("Config file is not a readable file: #{path}") { load_explicit(path) } }
      end
    end
  end

  def test_replacement_after_open_does_not_change_the_loaded_policy
    Dir.mktmpdir do |root|
      path = File.join(root, "policy.yml")
      File.write(path, VALID)
      attacker = File.join(root, "attacker.yml")
      File.write(attacker, IGNORE)
      opens = 0
      hook = Module.new do
        define_method(:open) do |*args, **options, &block|
          io = super(*args, **options, &block)
          if args.first == path
            opens += 1
            File.rename(attacker, path)
          end
          io
        end
      end
      File.singleton_class.prepend(hook)
      config = load_explicit(path)
      assert_equal 1, opens
      assert_equal [], config.ignore
      assert_equal IGNORE, File.read(path)
    end
  end

  def test_missing_platform_support_fails_closed
    Dir.mktmpdir do |root|
      path = File.join(root, "policy.yml")
      File.write(path, VALID)
      File.singleton_class.prepend(Module.new do
        define_method(:const_defined?) do |name, inherit = true|
          next super(name, inherit) unless name == :NOFOLLOW && Thread.current[:jobcompat_test_no_nofollow]

          false
        end
      end)
      Thread.current[:jobcompat_test_no_nofollow] = true
      error = assert_rejected("Safe config file opening is not supported on this platform.") { load_explicit(path) }
      assert_equal "config_error", error.category
    ensure
      Thread.current[:jobcompat_test_no_nofollow] = false
    end
  end

  def test_growth_after_the_size_check_is_detected
    Dir.mktmpdir do |root|
      fake_path = File.join(root, "grow.yml")
      io = StringIO.new("version: 1\n# " + "x" * 40 + "\n")
      stat = Struct.new(:file?, :size).new(true, 10)
      io.define_singleton_method(:stat) { stat }
      stub = Module.new do
        define_method(:open) do |*args, **options, &block|
          args.first == fake_path ? io : super(*args, **options, &block)
        end
      end
      File.singleton_class.prepend(stub)
      error = assert_rejected("Configuration exceeds the size limit of 20 bytes.") { load_explicit(fake_path, config_bytes: 20) }
      assert_equal "resource_limit", error.category
      assert io.closed?
    end
  end

  def test_yaml_nesting_and_event_limits
    assert_equal "Configuration exceeds the YAML nesting limit of 32.",
                 limit("version: 1\nscan:\n  exclude: " + "[" * 31 + "]" * 31 + "\n")
    error = assert_raises(Jobcompat::Error) { from_source("version: 1\nscan:\n  exclude: " + "[" * 30 + "]" * 30 + "\n") }
    assert_equal "config_error", error.category
    assert_equal "Configuration exceeds the YAML event limit of 5.", limit("version: 1\nscan:\n  exclude: []\n", yaml_events: 5)
  end

  def test_glob_ignore_and_size_limits
    list = (0...129).map { |index| "g#{index}/**/*.rb" }
    document = ->(count) { "version: 1\nscan:\n  exclude: []\n  include:\n" + list.first(count).map { |glob| "    - #{glob}\n" }.join }
    assert_equal "Configuration exceeds the scan glob limit of 128.", limit(document.call(129))
    assert_equal 127, from_source(document.call(127)).includes.length
    assert_equal "Configuration exceeds the scan glob length limit of 1024 bytes.",
                 limit("version: 1\nscan:\n  include:\n    - " + "a" * 1030 + "\n")
    entries = (0...1025).map { |index| "  - rule: JC003\n    worker: W#{index}\n    reason: x\n" }.join
    assert_equal "Configuration exceeds the ignore entry limit of 1024.", limit("version: 1\nignore:\n" + entries)
    assert_equal "Configuration exceeds the size limit of 1048576 bytes.", limit("# " + "x" * 1_048_575 + "\n")
  end

  def test_unknown_keys_are_reported_without_their_names
    {
      "version: 1\nMARKER_KEY_NAME: 1\n" => "config has unknown keys (1)",
      "version: 1\nscan:\n  MARKER_KEY_NAME: 1\n" => "scan has unknown keys (1)",
      "version: 1\nignore:\n  - rule: JC003\n    worker: A\n    reason: x\n    MARKER_KEY_NAME: 1\n" => "ignore[0] has unknown keys (1)",
      "version: 1\n1: MARKER_KEY_NAME\n" => "config has unknown keys (1)",
      "version: 1\n? [MARKER_KEY_NAME, 2]\n: value\n" => "config has unknown keys (1)"
    }.each do |source, message|
      error = assert_rejected(message) { from_source(source) }
      assert_equal "config_error", error.category
      refute_includes error.message, "MARKER"
    end
  end

  def test_yaml_failures_use_fixed_messages
    {
      "version: 1\nignore: !ruby/object:TAG_MARKER_NAME {TAG_KEY: 1}\n" => "Invalid config: unsupported YAML tag or class",
      "version: 1\nignore: &entry []\nscan: *entry\n" => "Invalid config: YAML aliases are not allowed",
      "version: 1\nignore: &TAG_MARKER_NAME []\nscan: *TAG_MARKER_NAME\n" => "Invalid config: YAML aliases are not allowed"
    }.each do |source, message|
      error = assert_rejected(message) { from_source(source) }
      assert_equal "config_error", error.category
    end
    error = assert_raises(Jobcompat::Error) { from_source("version: 1\nignore: !!binary #{["TAG_MARKER_NAME"].pack("m0")}\n") }
    assert_equal "config_error", error.category
    refute_includes error.message, "MARKER"
    ["version: [MARKER_NAME\n", "version: 1\n\tbroken: 1\n",
     "version: 1\nignore:\n  - rule: JC003\n    worker: A\xFFJob\n    reason: x\n".b].each do |source|
      error = assert_raises(Jobcompat::Error) { from_source(source) }
      assert_equal "config_error", error.category
      assert_match(/\AInvalid config: (malformed YAML at line \d+, column \d+|invalid text encoding)\z/, error.message)
      refute_includes error.message, "MARKER"
    end
    duplicate = "version: 1\nignore:\n  - {rule: JC003, worker: A, reason: x}\n  - {rule: JC003, worker: A, reason: y}\n"
    assert_rejected("ignore[1] duplicates ignore[0]") { from_source(duplicate) }
  end

  def test_base_commit_policy_modes
    with_repository do |dir|
      base = commit(dir, "app/other.rb" => "# fixture\n")
      repository = Jobcompat::GitRepository.new(dir)
      defaults = Jobcompat::Config.load(repository: repository, base_sha: base)
      assert_nil defaults.display_path
      assert_equal Jobcompat::Config.defaults.includes, defaults.includes
      policy = commit(dir, ".jobcompat.yml" => IGNORE)
      config = Jobcompat::Config.load(repository: repository, base_sha: policy)
      assert_equal "git:#{policy}:.jobcompat.yml", config.display_path
      assert_equal 1, config.ignore.length
    end
  end

  def test_base_commit_policy_rejects_non_regular_entries
    with_repository do |dir|
      seed = commit(dir, "app/other.rb" => "# fixture\n")
      repository = Jobcompat::GitRepository.new(dir)
      File.symlink("/etc/hosts", File.join(dir, ".jobcompat.yml"))
      git(dir, "add", "-A")
      git(dir, "commit", "-qm", "symlink")
      symlink = git(dir, "rev-parse", "HEAD")
      File.unlink(File.join(dir, ".jobcompat.yml"))
      git(dir, "update-index", "--add", "--cacheinfo", "160000,#{seed},.jobcompat.yml")
      git(dir, "commit", "-qm", "gitlink")
      gitlink = git(dir, "rev-parse", "HEAD")
      {symlink => "120000", gitlink => "160000"}.each do |sha, mode|
        assert_equal mode, repository.policy_entry(sha)[:mode]
        error = assert_rejected("Base commit configuration is not a regular file: .jobcompat.yml") do
          Jobcompat::Config.load(repository: repository, base_sha: sha)
        end
        assert_equal "config_error", error.category
      end
    end
  end

  def test_git_failures_are_not_treated_as_missing_policy
    repository = Object.new
    repository.define_singleton_method(:policy_entry) { |*| raise Jobcompat::Error.git("Could not read Git tree x.") }
    error = assert_raises(Jobcompat::Error) { Jobcompat::Config.load(repository: repository, base_sha: "0" * 40) }
    assert_equal "git_error", error.category
  end

  def test_base_policy_entry_with_missing_or_invalid_size_is_a_git_error
    [nil, "-", -1].each do |bad_size|
      policy_source = Object.new
      policy_source.define_singleton_method(:policy_entry) do |_sha|
        {mode: "100644", type: "blob", oid: "0" * 40, size: bad_size}
      end
      error = assert_raises(Jobcompat::Error) { Jobcompat::Config.load(repository: policy_source, base_sha: "0" * 40) }
      assert_equal "git_error", error.category
      assert_equal "Git tree contains an unavailable blob.", error.message
    end

    # Unsupported modes still report config_error even when ls-tree size is nil ("-").
    %w[040000 120000 160000].each do |non_regular_mode|
      policy_source = Object.new
      policy_source.define_singleton_method(:policy_entry) do |_sha|
        {mode: non_regular_mode, type: non_regular_mode == "040000" ? "tree" : "commit", oid: "0" * 40, size: nil}
      end
      error = assert_raises(Jobcompat::Error) { Jobcompat::Config.load(repository: policy_source, base_sha: "0" * 40) }
      assert_equal "config_error", error.category
      assert_equal "Base commit configuration is not a regular file: .jobcompat.yml", error.message
    end
  end

  def test_base_blob_and_explicit_file_share_diagnostics
    with_repository do |dir|
      base = commit(dir, ".jobcompat.yml" => "version: [\n")
      path = File.join(dir, "explicit.yml")
      File.write(path, "version: [\n")
      base_error = assert_raises(Jobcompat::Error) { Jobcompat::Config.load(repository: Jobcompat::GitRepository.new(dir), base_sha: base) }
      file_error = assert_raises(Jobcompat::Error) { load_explicit(path) }
      assert_equal "config_error", base_error.category
      assert_equal base_error.message, file_error.message
    end
  end

  def test_base_policy_decimal_and_malformed_size_classification
    real_git = ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "git") }.find { |path| File.executable?(path) }
    with_repository do |dir|
      # "version: 1" without trailing newline is exactly 10 bytes.
      sha = commit(dir, ".jobcompat.yml" => "version: 1", "app/a.rb" => "# 12345\n")
      policy_oid = git(dir, "ls-tree", "-l", sha, "--", ".jobcompat.yml").split[2]

      # 1. Leading-zero decimal sizes ("08", "09", "010") parse in base 10:
      #    "010" == 10 matches the 10-byte policy blob and loads cleanly;
      #    "08" == 8 and "09" == 9 fail blob size verification as git_error (never internal_error).
      {"010" => 10, "08" => 8, "09" => 9}.each do |raw_size, expected_int|
        Dir.mktmpdir do |shim|
          File.write(File.join(shim, "git"), <<~SH)
            #!/bin/sh
            if [ "$1" = "ls-tree" ] && [ "$2" = "-l" ]; then
              /usr/bin/printf '100644 blob #{policy_oid} #{raw_size}\\t.jobcompat.yml\\0'
              exit 0
            fi
            exec "#{real_git}" "$@"
          SH
          File.chmod(0o755, File.join(shim, "git"))
          old_path = ENV["PATH"]
          begin
            ENV["PATH"] = "#{shim}#{File::PATH_SEPARATOR}#{old_path}"
            repo = Jobcompat::GitRepository.new(dir)
            entry = repo.policy_entry(sha)
            assert_equal expected_int, entry[:size]

            out = StringIO.new
            err = StringIO.new
            code = Jobcompat::CLI.start(["check", "--base", sha, "--head", sha, "--format", "json"], stdout: out, stderr: err, directory: dir)
            assert_empty err.string
            envelope = JSON.parse(out.string)
            if expected_int == 10
              assert_equal 0, code
              assert_equal "completed", envelope["status"]
              assert_equal "git:#{sha}:.jobcompat.yml", envelope.dig("configuration", "path")
            else
              assert_equal 2, code
              assert_equal "failed", envelope["status"]
              assert_nil envelope.dig("configuration", "path")
              assert_equal ["git_error"], envelope["diagnostics"].map { |d| d["category"] }
            end
          ensure
            ENV["PATH"] = old_path
          end
        end
      end

      # 2. Non-decimal / malformed size tokens fail closed as git_error, exit 2, failed envelope, configuration.path: null.
      %w[0x10 +10 -1 10_0 abc].each do |bad_token|
        Dir.mktmpdir do |shim|
          File.write(File.join(shim, "git"), <<~SH)
            #!/bin/sh
            if [ "$1" = "ls-tree" ] && [ "$2" = "-l" ]; then
              /usr/bin/printf '100644 blob #{policy_oid} #{bad_token}\\t.jobcompat.yml\\0'
              exit 0
            fi
            exec "#{real_git}" "$@"
          SH
          File.chmod(0o755, File.join(shim, "git"))
          old_path = ENV["PATH"]
          begin
            ENV["PATH"] = "#{shim}#{File::PATH_SEPARATOR}#{old_path}"
            out = StringIO.new
            err = StringIO.new
            code = Jobcompat::CLI.start(["check", "--base", sha, "--head", sha, "--format", "json"], stdout: out, stderr: err, directory: dir)
            assert_equal 2, code
            assert_empty err.string
            envelope = JSON.parse(out.string)
            assert_equal "failed", envelope["status"]
            assert_nil envelope.dig("configuration", "path")
            assert_equal [{"category" => "git_error", "message" => "Could not read Git tree #{sha}.", "location" => nil}], envelope["diagnostics"]
          ensure
            ENV["PATH"] = old_path
          end
        end
      end
    end
  end
end
