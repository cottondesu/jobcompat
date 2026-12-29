# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/temporary_repository"
require "timeout"

class GitLimitsTest < Minitest::Test
  include TemporaryRepository

  # Fault payloads are generated in Ruby and read from files because `printf` field
  # widths are not portable: uutils coreutils 0.10.0 (Ubuntu 26.04 hosted runner) rejects
  # `%1048577s` ("formatting width too large") and aborts for widths 65536..524288, so a
  # printf-based shim injects no fault at all on that platform.
  STDERR_OVERFLOW_BYTES = 1_048_577
  STDOUT_FLOOD_BYTES = 2_097_152

  def setup
    @real_git = ENV["PATH"].split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "git") }.find { |path| File.executable?(path) }
  end

  def repository(dir, **limits)
    Jobcompat::GitRepository.new(dir, budget: Jobcompat::Budget.new(**limits))
  end

  def limit(message)
    error = assert_raises(Jobcompat::Error) { yield }
    assert_equal "resource_limit", error.category
    assert_equal message, error.message
  end

  def tree_frames(dir, sha)
    git(dir, "ls-tree", "-l", "-z", sha).split("\0", -1).reject(&:empty?)
  end

  def test_tree_metadata_limits_apply_before_any_blob_read
    with_repository do |dir|
      commit(dir, ("a".."e").to_h { |name| ["#{name}.rb", "# #{name}\n"] })
      sha = git(dir, "rev-parse", "HEAD")
      frame = tree_frames(dir, sha).first.bytesize + 1
      {
        {tree_records: 4} => "Git tree exceeds the record limit of 4.",
        {tree_bytes: 50} => "Git tree metadata exceeds the limit of 50 bytes.",
        {tree_path: 3} => "Git tree entry path exceeds the limit of 3 bytes.",
        {tree_frame: frame - 2} => "Git tree frame exceeds the limit of #{frame - 2} bytes.",
      }.each do |limits, message|
        limit(message) { repository(dir, **limits).entries(sha) }
      end
      assert_equal 5, repository(dir, tree_frame: frame).entries(sha).length
      assert_equal 5, repository(dir, tree_records: 5).entries(sha).length
    end
  end

  def test_tree_record_limit_is_admitted_per_revision
    with_repository do |dir|
      commit(dir, (1..63).to_h { |i| ["f#{i}.rb", "# #{i}\n"] })
      base = git(dir, "rev-parse", "HEAD")
      commit(dir, "f1.rb" => "# changed\n")
      head = git(dir, "rev-parse", "HEAD")
      budget = Jobcompat::Budget.new(tree_records: 63)
      repository = Jobcompat::GitRepository.new(dir, budget: budget)
      assert_equal 63, repository.entries(base).length
      assert_equal 63, repository.entries(head).length
      builder = Jobcompat::SnapshotBuilder.new(repository, Jobcompat::Config.defaults, budget: budget)
      assert_equal 63, builder.build("base", "base", base).tracked_ruby.length
      assert_equal 63, builder.build("head", "head", head).tracked_ruby.length
      limit("Git tree exceeds the record limit of 62.") { repository(dir, tree_records: 62).entries(head) }
    end
  end

  def test_tree_records_include_directories
    with_repository do |dir|
      files = (1..4).to_h { |i| ["lib/a#{i}.rb", "# #{i}\n"] }.merge((1..3).to_h { |i| ["app/b#{i}.rb", "# #{i}\n"] })
      commit(dir, files)
      sha = git(dir, "rev-parse", "HEAD")
      assert_equal %w[app lib], git(dir, "ls-tree", "-r", "-t", "-d", "-z", sha).split("\0").reject(&:empty?).map { |record| record.split("\t", 2).last }
      # Seven files plus the app/ and lib/ directory records make nine tree records.
      assert_equal 7, repository(dir, tree_records: 9).entries(sha).length
      limit("Git tree exceeds the record limit of 8.") { repository(dir, tree_records: 8).entries(sha) }
    end
  end

  def test_blob_limit_is_inclusive_and_checked_before_requesting
    with_repository do |dir|
      commit(dir, "a.rb" => "x" * 16, "b.rb" => "y" * 12, "c.rb" => "z" * 12)
      sha = git(dir, "rev-parse", "HEAD")
      a, b, = repository(dir).entries(sha)
      assert_equal "x" * 16, repository(dir, blob_bytes: 16).read_blobs([a])["a.rb"]
      limit("Blob exceeds the per-file limit of 15 bytes.") { repository(dir, blob_bytes: 15).read_blobs([a]) }
      seen = []
      repository(dir, blob_bytes: 15).each_blob([b, a]) { |entry, data| seen << [entry.path, data] ; :stop }
      assert_equal [["b.rb", "y" * 12]], seen
      limit("Blob exceeds the per-file limit of 15 bytes.") { repository(dir, blob_bytes: 15).each_blob([b, a]) { |_, _| } }
    end
  end

  def test_pair_source_and_collection_limits
    with_repository do |dir|
      commit(dir, "a.rb" => "x" * 12, "b.rb" => "y" * 12)
      sha = git(dir, "rev-parse", "HEAD")
      a, b = repository(dir).entries(sha)
      repo = repository(dir, source_bytes: 20)
      repo.each_blob([a]) { |_entry, _data| nil }
      limit("Analysis exceeds the pair source limit of 20 bytes.") { repo.each_blob([b]) { |_entry, _data| nil } }
      limit("Requested blobs exceed the collection limit of 20 bytes.") { repository(dir, collection_bytes: 20).read_blobs([a, b]) }
      assert_equal 2, repository(dir, collection_bytes: 24).read_blobs([a, b]).length
    end
  end

  def test_policy_entry_modes
    with_repository do |dir|
      commit(dir, "app/other.rb" => "# fixture\n")
      absent = git(dir, "rev-parse", "HEAD")
      assert_nil repository(dir).policy_entry(absent)
      commit(dir, ".jobcompat.yml" => "version: 1\n")
      entry = repository(dir).policy_entry(git(dir, "rev-parse", "HEAD"))
      assert_equal %w[100644 blob], [entry[:mode], entry[:type]]
      assert_equal "version: 1\n", repository(dir).policy_blob(entry)
    end
    with_repository do |dir|
      commit(dir, "app/other.rb" => "# fixture\n")
      File.symlink("/etc/hosts", File.join(dir, ".jobcompat.yml"))
      commit(dir, {})
      assert_equal "120000", repository(dir).policy_entry(git(dir, "rev-parse", "HEAD"))[:mode]
    end
    with_repository do |dir|
      commit(dir, "app/other.rb" => "# fixture\n")
      sha = git(dir, "rev-parse", "HEAD")
      git(dir, "update-index", "--add", "--cacheinfo", "160000,#{sha},.jobcompat.yml")
      git(dir, "commit", "-qm", "gitlink")
      entry = repository(dir).policy_entry(git(dir, "rev-parse", "HEAD"))
      assert_equal %w[160000 commit], [entry[:mode], entry[:type]]
    end
  end

  def with_shim(mode, cat_mode: nil)
    Dir.mktmpdir do |shim|
      pid = File.join(shim, "pid")
      stderr_pad = File.join(shim, "stderr.pad")
      File.binwrite(stderr_pad, " " * STDERR_OVERFLOW_BYTES) if %w[stderr stderr-end].include?(mode)
      File.write(File.join(shim, "git"), <<~SH)
        #!/bin/sh
        echo $$ > "#{pid}"
        case "#{mode}:$1" in
          stdout:*) /usr/bin/printf '%20000s' '' | tr ' ' 'x'; exit 0 ;;
          fail:*) exit 1 ;;
          stderr:cat-file) /bin/cat "#{stderr_pad}" >&2; exec "#{@real_git}" "$@" ;;
          catfile:cat-file) exec /bin/sh "#{shim}/cat_file.sh" "$@" ;;
          stderr-end:*) /bin/pwd -P; exec 1>&-; /bin/sleep 0.3; /bin/cat "#{stderr_pad}" >&2; exit 0 ;;
          slow-exit:*) /bin/pwd -P; exec 1>&-; exec /bin/sleep 30 ;;
          sizeless:ls-tree) /usr/bin/printf '100644 blob 0000000000000000000000000000000000000000 -\\tapp/a.rb\\0' ;;
          policy-sizeless:ls-tree) /usr/bin/printf '100644 blob 0000000000000000000000000000000000000000 -\\t.jobcompat.yml\\0' ;;
          policy-malformed:ls-tree) /usr/bin/printf '100644 blob 0000000000000000000000000000000000000000\\t.jobcompat.yml\\0' ;;
          policy-dir:ls-tree) /usr/bin/printf '040000 tree 0000000000000000000000000000000000000000 -\\t.jobcompat.yml\\0' ;;
          orphan:*) ( exec /bin/sleep 60 ) >&2 & echo $! > "#{shim}/orphan.pid"; exec "#{@real_git}" "$@" ;;
          policy:ls-tree) /usr/bin/printf '100644 blob 0000000000000000000000000000000000000000 12\t.jobcompat.yml\\0'; /usr/bin/printf '100644 blob 0000000000000000000000000000000000000000 12\t.jobcompat.yml\\0' ;;
          *) exec "#{@real_git}" "$@" ;;
        esac
      SH
      File.write(File.join(shim, "cat_file.sh"), <<~SH)
        #!/bin/sh
        read -r oid
        case "#{cat_mode}" in
          oid) printf '%s blob 4\\nDATA\\n' "0000000000000000000000000000000000000000" ;;
          type) printf '%s commit 4\\nDATA\\n' "$oid" ;;
          size) printf '%s blob 5\\nDATA\\n' "$oid" ;;
          short) printf '%s blob 4\\nDA' "$oid" ;;
          delimiter) printf '%s blob 4\\nDATAX' "$oid" ;;
          header) printf '%s blob 4%300s\\nDATA\\n' "$oid" "" ;;
          exit) exit 1 ;;
          sleep) exec sleep 30 ;;
        esac
      SH
      [File.join(shim, "git"), File.join(shim, "cat_file.sh")].each { |path| File.chmod(0o755, path) }
      old_path = ENV["PATH"]
      ENV["PATH"] = "#{shim}#{File::PATH_SEPARATOR}#{old_path}"
      yield pid
    ensure
      ENV["PATH"] = old_path if old_path
    end
  end

  def git_threads
    Thread.list.select { |thread| thread.backtrace.to_a.first.to_s.include?("git_repository.rb") }
  end

  def assert_child_gone(pid_file)
    pid = Integer(File.read(pid_file).strip)
    Timeout.timeout(5) do
      sleep 0.05 while Process.kill(0, pid)
    rescue Errno::ESRCH
      nil
    end
  end

  def with_clean_child(pid_file)
    threads = git_threads.size
    yield
    assert_child_gone(pid_file)
    Timeout.timeout(5) { sleep 0.05 until git_threads.size <= threads }
  end

  def test_batch_protocol_violations_are_git_errors
    with_repository do |dir|
      commit(dir, "a.rb" => "DATA")
      sha = git(dir, "rev-parse", "HEAD")
      {"oid" => "Invalid Git blob response.", "type" => "Invalid Git blob response.", "size" => "Invalid Git blob response.",
       "header" => "Invalid Git blob response.", "short" => "Incomplete Git blob response.",
       "delimiter" => "Incomplete Git blob response."}.each do |cat_mode, message|
        with_shim("catfile", cat_mode: cat_mode) do |pid|
          with_clean_child(pid) do
            repo = repository(dir, git_io_seconds: 2)
            entries = repo.entries(sha)
            error = assert_raises(Jobcompat::Error) { repo.read_blobs(entries) }
            assert_equal "git_error", error.category
            assert_equal message, error.message
          end
        end
      end
      with_shim("catfile", cat_mode: "exit") do |pid|
        with_clean_child(pid) do
          repo = repository(dir, git_io_seconds: 2)
          error = assert_raises(Jobcompat::Error) { repo.read_blobs(repo.entries(sha)) }
          assert_equal "git_error", error.category
        end
      end
    end
  end

  def test_git_time_and_stderr_limits_fail_closed_and_clean_up
    with_repository do |dir|
      commit(dir, "a.rb" => "DATA")
      sha = git(dir, "rev-parse", "HEAD")
      with_shim("catfile", cat_mode: "sleep") do |pid|
        with_clean_child(pid) do
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          limit("Git I/O exceeds the time limit of 1 seconds.") do
            Timeout.timeout(10) { repository(dir, git_io_seconds: 1).read_blobs(repository(dir).entries(sha)) }
          end
          assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 8
        end
      end
      with_shim("stderr") do |pid|
        with_clean_child(pid) do
          limit("Git stderr exceeds the total limit of 1048576 bytes.") { repository(dir).read_blobs(repository(dir).entries(sha)) }
        end
      end
    end
  end

  def test_stderr_overflow_at_the_end_is_never_success
    with_repository do |dir|
      with_shim("stderr-end") do |pid|
        with_clean_child(pid) do
          limit("Git stderr exceeds the total limit of 1048576 bytes.") { repository(dir) }
        end
      end
    end
  end

  def test_child_exit_wait_is_part_of_the_io_time_budget
    with_repository do |dir|
      with_shim("slow-exit") do |pid|
        with_clean_child(pid) do
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          limit("Git I/O exceeds the time limit of 1 seconds.") { repository(dir, git_io_seconds: 1) }
          assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 8
        end
      end
    end
  end

  def test_policy_lookup_rejects_a_second_frame_before_use
    with_repository do |dir|
      commit(dir, "a.rb" => "DATA")
      sha = git(dir, "rev-parse", "HEAD")
      with_shim("policy") do |pid|
        with_clean_child(pid) do
          error = assert_raises(Jobcompat::Error) { repository(dir).policy_entry(sha) }
          assert_equal "git_error", error.category
          assert_equal "Could not read Git tree #{sha}.", error.message
        end
      end
    end
  end

  def test_end_states_reclaim_the_child_and_keep_the_primary_error
    with_repository do |dir|
      commit(dir, "a.rb" => "x" * 4, "b.rb" => "y" * 4, "c.rb" => "z" * 4)
      with_shim("pass") do |pid|
        repo = repository(dir)
        entries = repo.entries(git(dir, "rev-parse", "HEAD"))
        with_clean_child(pid) { assert_equal({"a.rb" => "x" * 4, "b.rb" => "y" * 4, "c.rb" => "z" * 4}, repo.read_blobs(entries)) }
        with_clean_child(pid) do
          seen = nil
          repo.each_blob(entries) { |entry, data| seen = [entry.path, data]; :stop }
          assert_equal ["a.rb", "x" * 4], seen
        end
        with_clean_child(pid) do
          error = assert_raises(RuntimeError) { repo.each_blob(entries) { raise "consumer failed" } }
          assert_equal "consumer failed", error.message
        end
      end
    end
  end

  def test_reader_that_outlives_the_child_is_an_error_and_is_reclaimed
    with_repository do |dir|
      with_shim("orphan") do |pid|
        orphan = nil
        begin
          with_clean_child(pid) do
            error = assert_raises(Jobcompat::Error) { repository(dir) }
            assert_equal "git_error", error.category
            assert_equal "Git stderr reader did not terminate.", error.message
            orphan = Integer(File.read(File.join(File.dirname(pid), "orphan.pid")))
          end
        ensure
          begin
            Process.kill("KILL", orphan) if orphan
          rescue Errno::ESRCH
            nil
          end
        end
      end
    end
  end

  def test_short_responses_and_git_failures_are_bounded
    with_repository do |dir|
      commit(dir, "app/other.rb" => "# fixture\n")
      with_shim("stdout") do |pid|
        with_clean_child(pid) do
          limit("Git response exceeds the limit of 16384 bytes.") { repository(dir) }
        end
      end
      with_shim("fail") do |pid|
        with_clean_child(pid) do
          error = assert_raises(Jobcompat::Error) { repository(dir) }
          assert_equal "git_error", error.category
          assert_equal "Not inside a Git repository.", error.message
        end
      end
    end
  end

  def test_regular_tree_entry_without_a_size_is_a_git_error
    with_repository do |dir|
      commit(dir, "app/a.rb" => "# a\n")
      sha = git(dir, "rev-parse", "HEAD")
      with_shim("sizeless") do |pid|
        with_clean_child(pid) do
          error = assert_raises(Jobcompat::Error) { repository(dir).entries(sha) }
          assert_equal "git_error", error.category
          assert_equal "Git tree contains an unavailable blob.", error.message
        end
      end
    end
  end

  def test_base_policy_missing_size_and_malformed_metadata_are_git_errors
    with_repository do |dir|
      commit(dir, "app/a.rb" => "# a\n")
      sha = git(dir, "rev-parse", "HEAD")

      with_shim("policy-sizeless") do |pid|
        with_clean_child(pid) do
          error = assert_raises(Jobcompat::Error) { repository(dir).policy_entry(sha) }
          assert_equal "git_error", error.category
          assert_equal "Git tree contains an unavailable blob.", error.message
        end
        out = StringIO.new
        err = StringIO.new
        code = Jobcompat::CLI.start(["check", "--base", sha, "--head", sha, "--format", "json"], stdout: out, stderr: err, directory: dir)
        assert_equal 2, code
        assert_empty err.string
        envelope = JSON.parse(out.string)
        assert_equal "failed", envelope["status"]
        assert_nil envelope.dig("configuration", "path")
        assert_equal [{"category" => "git_error", "message" => "Git tree contains an unavailable blob.", "location" => nil}], envelope["diagnostics"]
      end

      with_shim("policy-malformed") do |pid|
        with_clean_child(pid) do
          error = assert_raises(Jobcompat::Error) { repository(dir).policy_entry(sha) }
          assert_equal "git_error", error.category
          assert_equal "Could not read Git tree #{sha}.", error.message
        end
      end

      with_shim("policy-dir") do |pid|
        with_clean_child(pid) do
          repo = repository(dir)
          error = assert_raises(Jobcompat::Error) { Jobcompat::Config.load(repository: repo, base_sha: sha) }
          assert_equal "config_error", error.category
          assert_equal "Base commit configuration is not a regular file: .jobcompat.yml", error.message
        end
      end
    end
  end

  def test_batch_header_limit_is_inclusive_with_newline_terminator
    with_repository do |dir|
      commit(dir, "a.rb" => "DATA")
      sha = git(dir, "rev-parse", "HEAD")
      entries = repository(dir).entries(sha)
      header_limit = Jobcompat::Limits::BATCH_HEADER_BYTES
      # "<40-char oid> blob " is 46 bytes and "4\n" is 2 bytes, so padding zeros
      # produce exact consumed header lengths of limit - 1, limit, and limit + 1.
      [header_limit - 1, header_limit, header_limit + 1].each do |header_bytes|
        padding = "0" * (header_bytes - 48)
        Dir.mktmpdir do |shim|
          pid_file = File.join(shim, "pid")
          File.write(File.join(shim, "git"), <<~SH)
            #!/bin/sh
            echo $$ > "#{pid_file}"
            if [ "$1" = "cat-file" ]; then
              read -r oid
              printf '%s blob #{padding}4\\nDATA\\n' "$oid"
              exit 0
            fi
            exec "#{@real_git}" "$@"
          SH
          File.chmod(0o755, File.join(shim, "git"))
          old_path = ENV["PATH"]
          begin
            ENV["PATH"] = "#{shim}#{File::PATH_SEPARATOR}#{old_path}"
            with_clean_child(pid_file) do
              repo = repository(dir, git_io_seconds: 2)
              if header_bytes <= header_limit
                assert_equal({"a.rb" => "DATA"}, repo.read_blobs(entries), "expected #{header_bytes}-byte header to be accepted")
              else
                error = assert_raises(Jobcompat::Error) { repo.read_blobs(entries) }
                assert_equal "git_error", error.category
                assert_equal "Invalid Git blob response.", error.message
              end
            end
          ensure
            ENV["PATH"] = old_path
          end
        end
      end
    end
  end

  def with_gated_stderr_shim(overflow: true)
    Dir.mktmpdir do |shim|
      pid_file = File.join(shim, "pid")
      helper_pid_file = File.join(shim, "helper.pid")
      ready = File.join(shim, "ready.fifo")
      gate = File.join(shim, "gate.fifo")
      File.mkfifo(ready)
      File.mkfifo(gate)
      stderr_pad = File.join(shim, "stderr.pad")
      File.binwrite(stderr_pad, " " * STDERR_OVERFLOW_BYTES) if overflow
      payload_cmd = overflow ? "/bin/cat \"#{stderr_pad}\" >&2" : ":"
      File.write(File.join(shim, "git"), <<~SH)
        #!/bin/sh
        echo $$ > "#{pid_file}"
        /bin/pwd -P
        exec 1>&-
        (
          echo $$ > "#{helper_pid_file}"
          printf 'ready\\n' > "#{ready}"
          read -r _ < "#{gate}"
          #{payload_cmd}
        ) &
        exit 0
      SH
      File.chmod(0o755, File.join(shim, "git"))
      old_path = ENV["PATH"]
      begin
        ENV["PATH"] = "#{shim}#{File::PATH_SEPARATOR}#{old_path}"
        yield pid_file, ready, gate, helper_pid_file
      ensure
        ENV["PATH"] = old_path
        if File.exist?(helper_pid_file)
          begin
            Process.kill("KILL", Integer(File.read(helper_pid_file).strip))
          rescue Errno::ESRCH, ArgumentError
            nil
          end
        end
      end
    end
  end

  def test_stderr_completion_race_and_reader_failures_never_succeed
    # 1. Synchronized post-exit stderr overflow (no fixed sleep): main child exits 0,
    #    then gated writer emits > 1 MiB on stderr. Must fail with resource_limit.
    with_repository do |dir|
      with_gated_stderr_shim(overflow: true) do |pid_file, ready, gate, _helper_pid|
        releaser = Thread.new do
          File.open(ready, "r", &:gets)
          File.open(gate, "w") { |io| io.puts("go") }
        end
        begin
          with_clean_child(pid_file) do
            limit("Git stderr exceeds the total limit of 1048576 bytes.") { repository(dir) }
          end
        ensure
          releaser.join(5)
        end
      end
    end

    # 2. Deterministic reproduction of the C1-V join_reader deadline bypass:
    #    when the first operational join_reader times out (returns false) and the
    #    writer emits > 1 MiB immediately afterwards during cleanup, finish must
    #    already have failed closed and must never succeed via release.
    with_repository do |dir|
      with_gated_stderr_shim(overflow: true) do |pid_file, ready, gate, _helper_pid|
        git_process = Jobcompat::GitRepository.const_get(:GitProcess)
        intercepted = false
        gate_released = false
        hook = Module.new do
          define_method(:join_reader) do |seconds = 1.0|
            if Thread.current[:jobcompat_c03_race_hook] && !intercepted
              intercepted = true
              File.open(ready, "r", &:gets)
              File.open(gate, "w") { |io| io.puts("go") }
              gate_released = true
              return false
            end
            super(seconds)
          end
        end
        git_process.prepend(hook)
        Thread.current[:jobcompat_c03_race_hook] = true
        begin
          with_clean_child(pid_file) do
            error = assert_raises(Jobcompat::Error) { repository(dir) }
            assert_includes %w[git_error resource_limit], error.category
          end
          assert intercepted
        ensure
          Thread.current[:jobcompat_c03_race_hook] = false
          unless gate_released
            Thread.new do
              File.open(gate, File::WRONLY | File::NONBLOCK) { |io| io.puts("go") }
            rescue StandardError
              nil
            end.join(1)
          end
        end
      end
    end

    # 3. Remaining git_io_seconds deadline applies while waiting for stderr EOF.
    with_repository do |dir|
      with_gated_stderr_shim(overflow: false) do |pid_file, ready, gate, _helper_pid|
        ready_thr = Thread.new { File.open(ready, "r", &:gets) }
        begin
          with_clean_child(pid_file) do
            limit("Git I/O exceeds the time limit of 0.4 seconds.") { repository(dir, git_io_seconds: 0.4) }
          end
          assert_equal "ready\n", ready_thr.value
        ensure
          ready_thr.join(2)
          begin
            File.open(gate, File::WRONLY | File::NONBLOCK) { |io| io.puts("go") }
          rescue StandardError
            nil
          end
        end
      end
    end

    # 4. Unexpected non-EOF reader error is never treated as normal EOF when child exits 0.
    with_repository do |dir|
      git_process = Jobcompat::GitRepository.const_get(:GitProcess)
      inject_reader_error = true
      hook = Module.new do
        define_method(:drain_stderr) do
          if inject_reader_error
            @error.define_singleton_method(:readpartial) { |*| raise IOError, "synthetic stderr read failure" }
          end
          super()
        end
      end
      git_process.prepend(hook)
      begin
        error = assert_raises(Jobcompat::Error) { repository(dir) }
        assert_equal "git_error", error.category
        assert_equal "Git stderr reader failed.", error.message
      ensure
        inject_reader_error = false
      end
    end
  end

  def test_real_git_children_are_reaped_after_early_stops
    with_repository do |dir|
      commit(dir, "a.rb" => "x" * 4, "b.rb" => "y" * 4, "c.rb" => "z" * 4)
      repo = repository(dir)
      entries = repo.entries(git(dir, "rev-parse", "HEAD"))
      threads = git_threads.size
      assert_raises(RuntimeError) do
        repo.each_blob(entries) { |_entry, _data| raise "consumer failed" }
      end
      Timeout.timeout(5) { sleep 0.05 until git_threads.size <= threads }
      seen = []
      repo.each_blob(entries) { |entry, _data| seen << entry.path; :stop }
      assert_equal ["a.rb"], seen
      Timeout.timeout(5) { sleep 0.05 until git_threads.size <= threads }
    end
  end

  def with_custom_git_shim(script_body)
    Dir.mktmpdir do |shim|
      pid_file = File.join(shim, "pid")
      File.write(File.join(shim, "git"), <<~SH)
        #!/bin/sh
        echo $$ > "#{pid_file}"
        #{script_body}
      SH
      File.chmod(0o755, File.join(shim, "git"))
      old_path = ENV["PATH"]
      ENV["PATH"] = "#{shim}#{File::PATH_SEPARATOR}#{old_path}"
      yield pid_file, shim
    ensure
      ENV["PATH"] = old_path if old_path
    end
  end

  def test_batch_stdout_completion_and_trailing_output_across_all_modes
    with_repository do |dir|
      commit(dir, "a.rb" => "DATA", "b.rb" => "MORE", ".jobcompat.yml" => "version: 1\n")
      sha = git(dir, "rev-parse", "HEAD")
      base_repo = repository(dir)
      rb_entries = base_repo.entries(sha).select { |entry| entry.path.end_with?(".rb") }
      policy = base_repo.policy_entry(sha)

      # 1. Expected frame + normal EOF succeeds across normal read_blobs, :stop, and policy_blob.
      valid_batch = <<~SH
        if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
          while IFS= read -r oid; do
            size=$("#{@real_git}" cat-file -s "$oid")
            printf '%s blob %s\\n' "$oid" "$size"
            "#{@real_git}" cat-file blob "$oid"
            printf '\\n'
          done
          exit 0
        fi
        exec "#{@real_git}" "$@"
      SH
      with_custom_git_shim(valid_batch) do |pid_file, _shim|
        with_clean_child(pid_file) do
          assert_equal({"a.rb" => "DATA", "b.rb" => "MORE"}, repository(dir).read_blobs(rb_entries))
        end
        with_clean_child(pid_file) do
          stopped = []
          repository(dir).each_blob(rb_entries) { |entry, body| stopped << [entry.path, body]; :stop }
          assert_equal [["a.rb", "DATA"]], stopped
        end
        with_clean_child(pid_file) do
          assert_equal "version: 1\n", repository(dir).policy_blob(policy)
        end
      end

      # 2 & 3. Unexpected single trailing byte and unexpected extra response frame
      #        with child exit 0 and stderr EOF must fail closed as git_error across
      #        normal read_blobs, early :stop, and policy_blob.
      {
        "trailing_byte" => 'printf "X"',
        "extra_response" => 'printf "%s blob %s\\n" "$oid" "$size"; "' + @real_git + '" cat-file blob "$oid"; printf "\\n"'
      }.each do |_kind, extra_cmd|
        trailing_batch = <<~SH
          if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
            read -r oid
            size=$("#{@real_git}" cat-file -s "$oid")
            printf '%s blob %s\\n' "$oid" "$size"
            "#{@real_git}" cat-file blob "$oid"
            printf '\\n'
            #{extra_cmd}
            exit 0
          fi
          exec "#{@real_git}" "$@"
        SH
        with_custom_git_shim(trailing_batch) do |pid_file, _shim|
          with_clean_child(pid_file) do
            error = assert_raises(Jobcompat::Error) { repository(dir, git_io_seconds: 2).read_blobs([rb_entries.first]) }
            assert_equal "git_error", error.category
            assert_equal "Invalid Git blob response.", error.message
          end
          with_clean_child(pid_file) do
            error = assert_raises(Jobcompat::Error) do
              repository(dir, git_io_seconds: 2).each_blob(rb_entries) { |_entry, _body| :stop }
            end
            assert_equal "git_error", error.category
            assert_equal "Invalid Git blob response.", error.message
          end
          with_clean_child(pid_file) do
            error = assert_raises(Jobcompat::Error) { repository(dir, git_io_seconds: 2).policy_blob(policy) }
            assert_equal "git_error", error.category
            assert_equal "Invalid Git blob response.", error.message
          end
        end
      end

      # 4. Large trailing stdout flood (pipe backpressure) fails after bounded 1-byte
      #    probe without unbounded read or deadlock, and cleanup reaps child.
      Dir.mktmpdir do |flood_dir|
        flood = File.join(flood_dir, "flood.txt")
        File.binwrite(flood, "Z" * STDOUT_FLOOD_BYTES)
        flood_batch = <<~SH
          if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
            read -r oid
            size=$("#{@real_git}" cat-file -s "$oid")
            printf '%s blob %s\\n' "$oid" "$size"
            "#{@real_git}" cat-file blob "$oid"
            printf '\\n'
            /bin/cat "#{flood}"
            exit 0
          fi
          exec "#{@real_git}" "$@"
        SH
        with_custom_git_shim(flood_batch) do |pid_file, _shim|
          with_clean_child(pid_file) do
            error = assert_raises(Jobcompat::Error) { Timeout.timeout(5) { repository(dir, git_io_seconds: 2).read_blobs([rb_entries.first]) } }
            assert_equal "git_error", error.category
            assert_equal "Invalid Git blob response.", error.message
          end
        end
      end

      # 5. Missing stdout EOF after valid response + delimiter respects shared git_io_seconds deadline.
      Dir.mktmpdir do |hold_dir|
        ready = File.join(hold_dir, "ready.fifo")
        gate = File.join(hold_dir, "gate.fifo")
        holder_pid_file = File.join(hold_dir, "holder.pid")
        File.mkfifo(ready)
        File.mkfifo(gate)
        no_eof_batch = <<~SH
          if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
            read -r oid
            size=$("#{@real_git}" cat-file -s "$oid")
            printf '%s blob %s\\n' "$oid" "$size"
            "#{@real_git}" cat-file blob "$oid"
            printf '\\n'
            (
              echo $$ > "#{holder_pid_file}"
              printf 'ready\\n' > "#{ready}"
              read -r _ < "#{gate}"
            ) &
            exit 0
          fi
          exec "#{@real_git}" "$@"
        SH
        with_custom_git_shim(no_eof_batch) do |pid_file, _shim|
          ready_thr = Thread.new { File.open(ready, "r", &:gets) }
          begin
            with_clean_child(pid_file) do
              limit("Git I/O exceeds the time limit of 0.4 seconds.") do
                repository(dir, git_io_seconds: 0.4).read_blobs([rb_entries.first])
              end
            end
            assert_equal "ready\n", ready_thr.value
          ensure
            ready_thr.join(2)
            File.open(gate, File::WRONLY | File::NONBLOCK) { |io| io.puts("go") } rescue nil
            if File.exist?(holder_pid_file)
              Process.kill("KILL", Integer(File.read(holder_pid_file).strip, 10)) rescue nil
            end
          end
        end
      end

      # 6. Synchronized stderr overflow after batch stdout EOF still fails with resource_limit.
      Dir.mktmpdir do |sync_dir|
        ready = File.join(sync_dir, "ready.fifo")
        gate = File.join(sync_dir, "gate.fifo")
        helper_pid_file = File.join(sync_dir, "helper.pid")
        File.mkfifo(ready)
        File.mkfifo(gate)
        stderr_pad = File.join(sync_dir, "stderr.pad")
        File.binwrite(stderr_pad, " " * STDERR_OVERFLOW_BYTES)
        batch_stderr_overflow = <<~SH
          if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
            read -r oid
            size=$("#{@real_git}" cat-file -s "$oid")
            printf '%s blob %s\\n' "$oid" "$size"
            "#{@real_git}" cat-file blob "$oid"
            printf '\\n'
            exec 1>&-
            (
              echo $$ > "#{helper_pid_file}"
              printf 'ready\\n' > "#{ready}"
              read -r _ < "#{gate}"
              /bin/cat "#{stderr_pad}" >&2
            ) &
            exit 0
          fi
          exec "#{@real_git}" "$@"
        SH
        with_custom_git_shim(batch_stderr_overflow) do |pid_file, _shim|
          releaser = Thread.new do
            File.open(ready, "r", &:gets)
            File.open(gate, "w") { |io| io.puts("go") }
          end
          begin
            with_clean_child(pid_file) do
              limit("Git stderr exceeds the total limit of 1048576 bytes.") do
                repository(dir, git_io_seconds: 2).read_blobs([rb_entries.first])
              end
            end
          ensure
            releaser.join(5)
            if File.exist?(helper_pid_file)
              Process.kill("KILL", Integer(File.read(helper_pid_file).strip, 10)) rescue nil
            end
          end
        end
      end

      # 7. Sibling tree trailing non-NUL bytes (`entries` & `policy_entry`), short_stdout exact
      #    boundary (16,384 B pass / 16,385 B resource_limit), and GitProcess#finish invariant.
      tree_trailing = <<~SH
        if [ "$1" = "ls-tree" ]; then
          "#{@real_git}" "$@"
          printf 'X'
          exit 0
        fi
        exec "#{@real_git}" "$@"
      SH
      with_custom_git_shim(tree_trailing) do |pid_file, _shim|
        with_clean_child(pid_file) do
          error = assert_raises(Jobcompat::Error) { repository(dir).entries(sha) }
          assert_equal "git_error", error.category
          assert_equal "Could not read Git tree #{sha}.", error.message
        end
        with_clean_child(pid_file) do
          error = assert_raises(Jobcompat::Error) { repository(dir).policy_entry(sha) }
          assert_equal "git_error", error.category
          assert_equal "Could not read Git tree #{sha}.", error.message
        end
      end

      exact_short = <<~SH
        /usr/bin/printf '%16384s' '' | tr ' ' 'a'
        exit 0
      SH
      with_custom_git_shim(exact_short) do |pid_file, _shim|
        with_clean_child(pid_file) do
          assert_equal "a" * 16_384, repository(dir).root
        end
      end

      git_process_cls = Jobcompat::GitRepository.const_get(:GitProcess)
      proc_instance = git_process_cls.new(dir, ["version"], Jobcompat::Budget.new)
      begin
        error = assert_raises(Jobcompat::Error) { proc_instance.finish }
        assert_equal "git_error", error.category
        assert_equal "Unexpected Git output.", error.message
      ensure
        proc_instance.abort
      end
    end
  end

  def test_decimal_and_malformed_tree_sizes_classify_as_git_errors
    with_repository do |dir|
      commit(dir, "app/eight.rb" => "# 12345\n", "app/nine.rb" => "# 123456\n", "app/ten.rb" => "# 1234567\n")
      sha = git(dir, "rev-parse", "HEAD")
      lines = git(dir, "ls-tree", "-r", "-l", sha).lines.map(&:chomp)
      oid8 = lines.find { |line| line.end_with?("\tapp/eight.rb") }.split[2]
      oid9 = lines.find { |line| line.end_with?("\tapp/nine.rb") }.split[2]
      oid10 = lines.find { |line| line.end_with?("\tapp/ten.rb") }.split[2]

      # 1. Leading-zero decimal tokens "08", "09", "010" in `entries` parse in base 10 as 8, 9, 10.
      leading_zero_tree = <<~SH
        if [ "$1" = "ls-tree" ] && [ "$2" = "-r" ]; then
          /usr/bin/printf '100644 blob #{oid8} 08\\tapp/eight.rb\\000100644 blob #{oid9} 09\\tapp/nine.rb\\000100644 blob #{oid10} 010\\tapp/ten.rb\\000'
          exit 0
        fi
        exec "#{@real_git}" "$@"
      SH
      with_custom_git_shim(leading_zero_tree) do |pid_file, _shim|
        with_clean_child(pid_file) do
          parsed = repository(dir).entries(sha)
          assert_equal [["app/eight.rb", 8], ["app/nine.rb", 9], ["app/ten.rb", 10]], parsed.map { |entry| [entry.path, entry.size] }
        end
        out = StringIO.new
        err = StringIO.new
        code = Jobcompat::CLI.start(["check", "--base", sha, "--head", sha, "--format", "json"], stdout: out, stderr: err, directory: dir)
        assert_equal 0, code
        assert_equal "completed", JSON.parse(out.string)["status"]
      end

      # 2. Malformed tree frames (bad size tokens, missing tab, invalid OID, extra metadata column)
      #    fail closed as git_error (exit 2), never silently skipped and never internal_error.
      [
        "100644 blob #{oid8} 0x08\\tapp/eight.rb\\0",
        "100644 blob #{oid8} +8\\tapp/eight.rb\\0",
        "100644 blob #{oid8} -1\\tapp/eight.rb\\0",
        "100644 blob #{oid8} 8_0\\tapp/eight.rb\\0",
        "100644 blob not_an_oid 8\\tapp/eight.rb\\0",
        "100644 blob #{oid8} 8 extra\\tapp/eight.rb\\0",
        "corrupted_frame_without_tab\\0"
      ].each do |bad_frame|
        bad_tree = <<~SH
          if [ "$1" = "ls-tree" ] && [ "$2" = "-r" ]; then
            /usr/bin/printf '#{bad_frame}'
            exit 0
          fi
          exec "#{@real_git}" "$@"
        SH
        with_custom_git_shim(bad_tree) do |pid_file, _shim|
          with_clean_child(pid_file) do
            error = assert_raises(Jobcompat::Error) { repository(dir).entries(sha) }
            assert_equal "git_error", error.category
            assert_equal "Could not read Git tree #{sha}.", error.message
          end
        end
      end
    end
  end

  def test_batch_header_is_validated_and_admitted_before_any_payload_byte_is_read
    require "io/wait"
    git_process_cls = Jobcompat::GitRepository.const_get(:GitProcess)
    oid = "a" * 40
    other_oid = "b" * 40

    build_pipe_process = lambda do |wire_bytes, budget: Jobcompat::Budget.new|
      reader, writer = IO.pipe
      wake_r, wake_w = IO.pipe
      writer.write(wire_bytes)
      writer.close
      read_log = []
      reader.define_singleton_method(:readpartial) do |maxlen, *rest|
        chunk = super(maxlen, *rest)
        read_log << chunk.dup
        chunk
      end
      proc_obj = git_process_cls.allocate
      {
        output: reader, wake_reader: wake_r, buffer: +"".b, eof: false,
        budget: budget, stderr_overflow: false, stderr_error: nil
      }.each { |iv, val| proc_obj.instance_variable_set("@#{iv}", val) }
      [proc_obj, reader, [reader, writer, wake_r, wake_w], read_log]
    end

    # 1. 48 B, 255 B, and 256 B valid headers supplied simultaneously with "DATA\n" (5 B):
    #    read_line consumes ONLY the header bytes; 0 payload bytes are read into Ruby or @buffer,
    #    and all 5 payload+delimiter bytes remain unread in the OS pipe until read_exact.
    [48, 255, 256].each do |header_len|
      size_token = "4".rjust(header_len - 47, "0")
      header = "#{oid} blob #{size_token}\n"
      assert_equal header_len, header.bytesize
      proc_obj, reader, ios, read_log = build_pipe_process.call(header + "DATA\n")
      begin
        assert_equal header, proc_obj.read_line(Jobcompat::Limits::BATCH_HEADER_BYTES)
        assert_equal 0, proc_obj.buffered_bytes
        assert_equal header_len, read_log.sum(&:bytesize)
        # The 5 payload and delimiter bytes are still waiting in the pipe and
        # this check reads none of them (IO#nread does not exist on Ruby 4.0);
        # their exact count is fixed by the read_exact results and the EOF below.
        assert reader.wait_readable(0), "payload bytes were consumed with the header"
        assert_equal "DATA", proc_obj.read_exact(4, limit: 4)
        assert_equal "\n", proc_obj.read_exact(1, limit: 1)
        proc_obj.expect_eof!("Invalid Git blob response.")
      ensure
        ios.each { |io| io.close unless io.closed? }
      end
    end

    # 2. 257 B header supplied simultaneously with payload fails at 256 B without reading byte 257 or any payload byte.
    header_257 = "#{oid} blob #{"4".rjust(257 - 47, "0")}\n"
    assert_equal 257, header_257.bytesize
    proc_obj, reader, ios, read_log = build_pipe_process.call(header_257 + "DATA\n")
    begin
      err = assert_raises(Jobcompat::Error) { proc_obj.read_line(Jobcompat::Limits::BATCH_HEADER_BYTES) }
      assert_equal "git_error", err.category
      assert_equal "Invalid Git blob response.", err.message
      assert_equal 256, read_log.sum(&:bytesize)
      # Byte 257 and the payload are still waiting, unread and in order.
      assert_equal "\nDATA\n", reader.read(6)
    ensure
      ios.each { |io| io.close unless io.closed? }
    end

    # 3. End-to-end each_blob / read_blobs with instrumented GitProcess stdout IO:
    #    Wrong OID, wrong object type, wrong size, malformed headers, and post-header budget rejection
    #    all abort with ZERO payload bytes ever read by the application, and child/threads are reaped.
    with_repository do |dir|
      commit(dir, "a.rb" => "DATA", "b.rb" => "MORE")
      sha = git(dir, "rev-parse", "HEAD")
      entries = repository(dir).entries(sha)
      entry_a = entries.find { |e| e.path == "a.rb" }

      bytes_read_from_stdout = 0
      payload_substring_seen = false
      io_hook = Module.new do
        define_method(:initialize) do |directory, args, budget|
          super(directory, args, budget)
          if Thread.current[:test_instrument_batch_stdout] && args == ["cat-file", "--batch"]
            out_io = @output
            out_io.define_singleton_method(:readpartial) do |maxlen, *rest|
              chunk = super(maxlen, *rest)
              bytes_read_from_stdout += chunk.bytesize
              payload_substring_seen ||= chunk.include?("FORBIDDEN_PAYLOAD")
              chunk
            end
          end
        end
      end
      git_process_cls.prepend(io_hook)

      bad_headers = {
        "wrong_oid" => "#{other_oid} blob 4",
        "wrong_type" => "#{entry_a.oid} commit 4",
        "wrong_size" => "#{entry_a.oid} blob 999999",
        "malformed_hex_size" => "#{entry_a.oid} blob 0x4",
        "malformed_missing_fields" => "#{entry_a.oid} missing"
      }
      bad_headers.each do |case_name, bad_hdr|
        shim_body = <<~SH
          if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
            read -r _oid
            printf '%s\\nFORBIDDEN_PAYLOAD\\n' "#{bad_hdr}"
            exit 0
          fi
          exec "#{@real_git}" "$@"
        SH
        with_custom_git_shim(shim_body) do |pid_file, _shim|
          bytes_read_from_stdout = 0
          payload_substring_seen = false
          Thread.current[:test_instrument_batch_stdout] = true
          begin
            with_clean_child(pid_file) do
              err = assert_raises(Jobcompat::Error, case_name) { repository(dir).read_blobs([entry_a]) }
              assert_equal "git_error", err.category
              assert_equal "Invalid Git blob response.", err.message
            end
            assert_equal bad_hdr.bytesize + 1, bytes_read_from_stdout, "expected only header bytes for #{case_name}"
            refute payload_substring_seen, "payload must never be read for #{case_name}"
          ensure
            Thread.current[:test_instrument_batch_stdout] = false
          end
        end
      end

      # 4. Budget rejection at the post-header / pre-payload admission step reads 0 payload bytes.
      valid_hdr = "#{entry_a.oid} blob #{entry_a.size}"
      post_header_reject_shim = <<~SH
        if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
          read -r _oid
          printf '%s\\nFORBIDDEN_PAYLOAD\\n' "#{valid_hdr}"
          exit 0
        fi
        exec "#{@real_git}" "$@"
      SH
      with_custom_git_shim(post_header_reject_shim) do |pid_file, _shim|
        gated_budget = Jobcompat::Budget.new(blob_bytes: 4)
        admit_calls = 0
        gated_budget.define_singleton_method(:admit) do |key, value|
          if key == :blob_bytes
            admit_calls += 1
            return super(key, 5) if admit_calls == 2
          end
          super(key, value)
        end
        bytes_read_from_stdout = 0
        payload_substring_seen = false
        Thread.current[:test_instrument_batch_stdout] = true
        begin
          with_clean_child(pid_file) do
            err = assert_raises(Jobcompat::Error) do
              Jobcompat::GitRepository.new(dir, budget: gated_budget).read_blobs([entry_a])
            end
            assert_equal "resource_limit", err.category
          end
          assert_equal valid_hdr.bytesize + 1, bytes_read_from_stdout
          refute payload_substring_seen
        ensure
          Thread.current[:test_instrument_batch_stdout] = false
        end
      end

      # 5. Stalled partial header without newline respects shared git_io_seconds deadline and reaps child.
      stalled_header_shim = <<~SH
        if [ "$1" = "cat-file" ] && [ "$2" = "--batch" ]; then
          read -r _oid
          printf '%s blob ' "#{entry_a.oid}"
          sleep 5
          exit 0
        fi
        exec "#{@real_git}" "$@"
      SH
      with_custom_git_shim(stalled_header_shim) do |pid_file, _shim|
        with_clean_child(pid_file) do
          limit("Git I/O exceeds the time limit of 0.4 seconds.") do
            repository(dir, git_io_seconds: 0.4).read_blobs([entry_a])
          end
        end
      end
    end
  end
end
