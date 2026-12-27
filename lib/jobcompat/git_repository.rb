require "open3"
require_relative "limits"

module Jobcompat
  TreeEntry = Data.define(:path, :oid, :size)

  class GitRepository
    GIT_ENV = {"GIT_OPTIONAL_LOCKS" => "0", "GIT_NO_LAZY_FETCH" => "1", "GIT_NO_REPLACE_OBJECTS" => "1"}.freeze
    COMMIT_SHA = /\A[0-9a-f]{40,64}\z/
    BLOB_HEADER = /\A([0-9a-f]{40,64}) blob (\d+)\n\z/
    DECIMAL_SIZE = /\A\d+\z/
    REGULAR_FILE_MODES = %w[100644 100755].freeze
    POLICY_PATH = ".jobcompat.yml"
    attr_reader :root

    def initialize(directory, budget: Budget.new)
      @budget = budget
      @root = find_root(directory)
    end

    def resolve(ref, label)
      sha = capture(["rev-parse", "--verify", "--end-of-options", "#{ref}^{commit}"], chdir: root, strip: true)
      raise Error.git("#{label.capitalize} ref '#{ref}' does not resolve to a commit.") unless COMMIT_SHA.match?(sha)

      sha
    end

    def entries(sha)
      @budget.reset_tree
      records = []
      run(["ls-tree", "-r", "-t", "-l", "-z", "--full-tree", sha]) do |process|
        process.close_input
        process.each_frame(@budget.limit(:tree_frame)) do |frame|
          entry = admit_tree_frame(frame, sha)
          records << entry if entry
        end
        raise Error.git("Could not read Git tree #{sha}.") unless process.buffered_bytes.zero? && process.finish.success?
      end
      records.sort_by(&:path)
    end

    # Root-level .jobcompat.yml of one commit, or nil when the path is absent.
    def policy_entry(sha)
      frames = []
      run(["ls-tree", "-l", "-z", sha, "--", ":(literal)#{POLICY_PATH}"]) do |process|
        process.close_input
        process.each_frame(@budget.limit(:tree_frame)) do |frame|
          @budget.admit(:tree_frame, frame.bytesize)
          frames << frame
          raise Error.git("Could not read Git tree #{sha}.") if frames.length > 1
        end
        raise Error.git("Could not read Git tree #{sha}.") unless process.buffered_bytes.zero? && process.finish.success?
      end
      return nil if frames.empty?

      raise Error.git("Could not read Git tree #{sha}.") unless frames.one?

      parsed = parse_tree_frame(frames.first, sha, expected_path: POLICY_PATH)
      {mode: parsed[:mode], type: parsed[:type], oid: parsed[:oid], size: parsed[:size]}
    end

    def read_blobs(entries)
      @budget.admit(:collection_bytes, entries.sum(&:size))
      result = {}
      each_blob(entries, ledger: :collection) { |entry, data| result[entry.path] = data }
      result
    end

    # Streams blob payloads in entry order. Every entry is admitted before its
    # request is written, so an over-limit blob is never requested.
    def each_blob(entries, counter: :blob_bytes, ledger: :source)
      return if entries.empty?

      run(["cat-file", "--batch"]) do |process|
        entries.each do |entry|
          admit_blob(entry, counter, ledger)
          process.write("#{entry.oid}\n")
          # Read only up to the header's newline terminator (at most 256 bytes)
          # so zero payload bytes are read before syntax, OID, type, decimal
          # size, expected tree size, and budget admission succeed.
          header = process.read_line(Limits::BATCH_HEADER_BYTES)
          match = header&.match(BLOB_HEADER)
          raise Error.git("Invalid Git blob response.") unless match && match[1] == entry.oid

          header_size = parse_decimal_size(match[2], "Invalid Git blob response.")
          raise Error.git("Invalid Git blob response.") unless header_size == entry.size

          @budget.admit(counter, header_size)
          data = process.read_exact(header_size, limit: header_size)
          delimiter = process.read_exact(1, limit: 1)
          raise Error.git("Incomplete Git blob response.") unless data&.bytesize == header_size && delimiter == "\n"
          break if yield(entry, data) == :stop
        end
        process.expect_eof!("Invalid Git blob response.")
        raise Error.git("Git blob reader failed.") unless process.finish.success?
      end
      nil
    rescue IOError, Errno::EPIPE
      raise Error.git("Git blob reader failed.")
    end

    def policy_blob(entry)
      oid = entry[:oid]
      size = entry[:size]
      raise Error.git("Git tree contains an unavailable blob.") unless size.is_a?(Integer) && size >= 0 && COMMIT_SHA.match?(oid.to_s)

      data = nil
      item = TreeEntry.new(POLICY_PATH, oid, size)
      each_blob([item], counter: :policy_blob_bytes, ledger: :policy) do |_, blob|
        data = blob
        :stop
      end
      data.force_encoding(Encoding.default_external)
    end

    private

    def find_root(directory)
      output = capture(["rev-parse", "--show-toplevel"], chdir: directory)
      raise Error.git("Not inside a Git repository.") if output.nil? || output.empty?

      output
    end

    def capture(args, chdir:, strip: false)
      run(args, chdir: chdir) do |process|
        process.close_input
        output = process.read_to_end.force_encoding(Encoding.default_external)
        next nil unless process.finish.success?

        output = output.delete_suffix("\n")
        strip ? output.strip : output
      end
    end

    def run(args, chdir: root)
      process = GitProcess.new(chdir, args, @budget)
      completed = false
      begin
        result = yield process
        completed = true
        result
      ensure
        process.abort unless completed
      end
    end

    def admit_tree_frame(frame, sha)
      @budget.admit(:tree_frame, frame.bytesize)
      @budget.charge(:tree_bytes, frame.bytesize)
      @budget.charge(:tree_records, 1)
      _metadata, path = frame.split("\t", 2)
      @budget.admit(:tree_path, path.bytesize) if path
      parsed = parse_tree_frame(frame, sha)
      return nil unless parsed[:regular_blob]

      TreeEntry.new(parsed[:path], parsed[:oid], parsed[:size])
    end

    def parse_tree_frame(frame, sha, expected_path: nil)
      message = "Could not read Git tree #{sha}."
      metadata, path = frame.split("\t", 2)
      raise Error.git(message) if path.nil? || path.empty?
      raise Error.git(message) if expected_path && path != expected_path

      mode, type, oid, size, extra = metadata.to_s.split(" ")
      valid_header = mode && type && COMMIT_SHA.match?(oid.to_s) && size && extra.nil?
      raise Error.git(message) unless valid_header
      raise Error.git(message) unless size == "-" || DECIMAL_SIZE.match?(size)

      regular_blob = REGULAR_FILE_MODES.include?(mode) && type == "blob"
      raise Error.git("Git tree contains an unavailable blob.") if regular_blob && size == "-"

      parsed_size = size == "-" ? nil : parse_decimal_size(size, message)
      {mode: mode, type: type, oid: oid, size: parsed_size, path: path, regular_blob: regular_blob}
    end

    def parse_decimal_size(token, message)
      raise Error.git(message) unless token.is_a?(String) && DECIMAL_SIZE.match?(token)

      Integer(token, 10)
    rescue ArgumentError, TypeError
      raise Error.git(message)
    end

    def admit_blob(entry, counter, ledger)
      @budget.admit(counter, entry.size)
      @budget.charge(:collection_bytes, entry.size) if ledger == :collection
      @budget.charge(:source_bytes, entry.size) unless ledger == :policy
    end

    # One git child process with bounded, deadline-aware pipe I/O, a
    # concurrent stderr drain, and guaranteed reaping.
    class GitProcess
      CHUNK = 16_384
      GRACE = 1.0
      attr_reader :last_stderr

      def initialize(directory, args, budget)
        @budget = budget
        @buffer = +"".b
        @last_stderr = +"".b
        @stderr_total = 0
        @stderr_overflow = false
        @stderr_state = :running
        @stderr_error = nil
        @closing_stderr = false
        @eof = false
        @finished = false
        @input, @output, @error, @wait_thr = Open3.popen3(GIT_ENV, "git", *args, chdir: directory)
        begin
          @wake_reader, @wake_writer = IO.pipe
          @stderr_reader = Thread.new { drain_stderr }
          @stderr_reader.report_on_exception = false
        rescue StandardError
          stop_now
          raise Error.git("Could not start Git.")
        end
      rescue SystemCallError
        raise Error.git("Could not start Git.")
      end

      def close_input
        close(@input)
      end

      def close_output
        close(@output)
      end

      def buffered_bytes
        @buffer.bytesize
      end

      def write(data)
        loop do
          raise_stderr_overflow if @stderr_overflow
          raise Error.git("Git stderr reader failed.") if @stderr_error
          wait_writable
          written = @input.write_nonblock(data)
          return if written >= data.bytesize

          data = data.byteslice(written, data.bytesize - written)
        end
      end

      # Reads exactly `count` bytes. `limit` caps how many bytes may be
      # buffered ahead of consumption, so bytes beyond the response admitted
      # for the current entry are never read before its header is verified.
      def read_exact(count, limit: nil)
        while @buffer.bytesize < count
          return nil unless fill(limit)
        end
        @buffer.slice!(0, count)
      end

      # Reads one line including its trailing newline without reading past the
      # newline into subsequent payload bytes. `max_bytes` is the inclusive
      # limit on the consumed line (newline terminator included).
      def read_line(max_bytes)
        loop do
          if (index = @buffer.index("\n"))
            raise Error.git("Invalid Git blob response.") if index >= max_bytes

            return @buffer.slice!(0, index + 1)
          end
          raise Error.git("Invalid Git blob response.") if @buffer.bytesize >= max_bytes

          return nil unless fill(@buffer.bytesize + 1)
        end
      end

      def read_to_end
        data = +"".b
        limit = @budget.limit(:short_stdout)
        while fill(limit - data.bytesize + 1)
          chunk = @buffer.slice!(0, @buffer.bytesize)
          @budget.admit(:short_stdout, data.bytesize + chunk.bytesize)
          data << chunk
        end
        data
      end

      # Yields one frame at a time. A frame is bounded before it is read:
      # at most one frame of the limit size plus its terminator is buffered.
      def each_frame(max_bytes)
        loop do
          while (index = @buffer.index("\0"))
            yield @buffer.slice!(0, index + 1).delete_suffix("\0").force_encoding(Encoding.default_external)
          end
          return unless fill(max_bytes + 1, :tree_frame)
        end
      end

      # Closes stdin and verifies bounded stdout EOF within the shared Git I/O
      # deadline. At most one byte is probed so trailing or extra responses fail
      # immediately without reading unbounded stdout.
      def expect_eof!(message = "Unexpected Git output.")
        close_input
        raise Error.git(message) if !@buffer.empty? || fill(1)
      end

      # Closes stdin, confirms stdout reached EOF with no unconsumed bytes,
      # confirms child exit and stderr reader terminal EOF within the shared I/O
      # time budget, verifies reader overflow/error status, and releases every
      # resource before returning.
      def finish
        close_input
        raise Error.git("Unexpected Git output.") unless @eof && @buffer.empty?
        status = reap
        await_stderr
        status
      ensure
        release
      end

      # Abnormal end: budget-independent bounded reclamation of pipes, child,
      # and stderr reader. A secondary failure never masks the primary error.
      def abort
        release
      rescue StandardError
        nil
      end

      private

      def drain_stderr
        loop do
          chunk = @error.readpartial(CHUNK)
          @stderr_total += chunk.bytesize
          room = Limits::STDERR_RETAINED_BYTES - @last_stderr.bytesize
          @last_stderr << chunk.byteslice(0, room) if room.positive?
          if @stderr_total > @budget.limit(:stderr_total)
            @stderr_overflow = true
            @stderr_state = :overflow
            wake
            return
          end
        end
      rescue EOFError
        @stderr_state = :eof
      rescue StandardError => error
        if @closing_stderr && (error.is_a?(IOError) || error.is_a?(SystemCallError))
          @stderr_state = :closed
        else
          @stderr_error = error
          @stderr_state = :error
          wake
        end
      end

      def wake
        @wake_writer.write_nonblock("x")
      rescue IOError, SystemCallError, ThreadError
        nil
      end

      # Appends one chunk to the buffer. With a `limit`, no more than `limit`
      # bytes are ever buffered ahead of consumption; reaching the limit
      # without a complete unit fails before more bytes are accepted.
      def fill(limit = nil, over = nil)
        return false if @eof
        raise_stderr_overflow if @stderr_overflow
        raise Error.git("Git stderr reader failed.") if @stderr_error

        if limit && @buffer.bytesize >= limit
          if over == :tree_frame
            @budget.exceeded(:tree_frame)
          else
            raise Error.git("Invalid Git blob response.")
          end
        end
        wanted = limit ? [CHUNK, limit - @buffer.bytesize].min : CHUNK
        wait_readable
        @buffer << @output.readpartial(wanted)
        true
      rescue EOFError
        @eof = true
        false
      end

      def wait_readable
        loop do
          remaining = @budget.remaining(:git_io_seconds)
          raise_time_limit if remaining <= 0.0

          started = clock
          ready = IO.select([@output, @wake_reader], nil, nil, remaining)
          @budget.charge(:git_io_seconds, clock - started)
          raise_time_limit if ready.nil?
          raise_stderr_overflow if @stderr_overflow
          raise Error.git("Git stderr reader failed.") if @stderr_error
          return if ready.first.include?(@output)
        end
      end

      def wait_writable
        remaining = @budget.remaining(:git_io_seconds)
        raise_time_limit if remaining <= 0.0

        started = clock
        ready = IO.select(nil, [@input], nil, remaining)
        @budget.charge(:git_io_seconds, clock - started)
        raise_time_limit if ready.nil?
      end

      def raise_time_limit
        @budget.exceeded(:git_io_seconds)
      end

      def raise_stderr_overflow
        @budget.charge(:stderr_total, @stderr_total)
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def reap
        status = wait_for_exit(GRACE)
        return status if status

        signal("TERM")
        status = wait_for_exit(GRACE)
        unless status
          signal("KILL")
          wait_for_exit(GRACE)
        end
        raise Error.git("Git process did not terminate.")
      end

      # Waits for the child for at most `seconds`; the wait consumes the
      # shared Git I/O time budget and never outlives the remaining deadline.
      def wait_for_exit(seconds)
        charge_wait(seconds) { |limit| @wait_thr.join(limit)&.value }
      end

      def signal(name)
        Process.kill(name, @wait_thr.pid)
      rescue SystemCallError
        nil
      end

      # Confirms the stderr reader reached a terminal state within the
      # operational grace window and shared Git I/O time budget, then checks
      # its final overflow and error state. If the reader has not terminated by
      # the operational deadline, fails closed immediately into cleanup.
      def await_stderr
        terminated = charge_wait(GRACE) { |limit| join_reader(limit) }
        raise_stderr_overflow if @stderr_overflow
        raise Error.git("Git stderr reader failed.") if @stderr_error
        raise Error.git("Git stderr reader did not terminate.") unless terminated
        raise_stderr_overflow if @stderr_overflow || @stderr_state == :overflow
        raise Error.git("Git stderr reader failed.") if @stderr_error || @stderr_state != :eof
      end

      # Bounded waits for the child and the reader. Every operational wait
      # consumes the shared Git I/O time budget; if shortened by the remaining
      # I/O deadline and still unfinished, the time limit is raised.
      def charge_wait(seconds)
        remaining = @budget.remaining(:git_io_seconds)
        raise_time_limit if remaining <= 0.0

        capped = remaining < seconds
        limit = capped ? remaining : seconds
        started = clock
        result = yield limit
        @budget.charge(:git_io_seconds, clock - started)
        raise_time_limit if !result && capped
        result
      end

      # Pure cleanup: releases every pipe and reclaims any surviving child or
      # stderr reader independently of the I/O budget and with bounded waits.
      # Never decides operational success and never masks a primary error.
      def release
        return if @finished

        @finished = true
        @closing_stderr = true
        close_fds
        reclaim_child
        close(@error)
        unless join_reader(GRACE)
          @stderr_reader&.kill
          join_reader(GRACE)
        end
        return if $!

        raise Error.git("Git process did not terminate.") if @wait_thr&.alive?
        raise Error.git("Git stderr reader did not terminate.") if @stderr_reader&.alive?
      end

      def reclaim_child
        return unless @wait_thr&.alive?

        signal("TERM")
        return unless @wait_thr.join(GRACE).nil?

        signal("KILL")
        @wait_thr.join(GRACE)
      rescue StandardError
        nil
      end

      # Joins the stderr reader for at most `seconds` and returns true once
      # it has finished. A finished thread is never joined again, so its
      # final state cannot be re-raised into the caller.
      def join_reader(seconds = GRACE)
        reader = @stderr_reader
        return true unless reader&.alive?

        reader.join(seconds)
        !reader.alive?
      rescue StandardError
        !reader&.alive?
      end

      def close_fds
        [@input, @output, @wake_reader, @wake_writer].each { |io| close(io) }
      end

      def stop_now
        [@input, @output, @error, @wake_reader, @wake_writer].each { |io| close(io) }
        signal("KILL")
        @wait_thr.join(GRACE)
      rescue StandardError
        nil
      end

      def close(io)
        io.close unless io.nil? || io.closed?
      rescue IOError, SystemCallError
        nil
      end
    end
    private_constant :GitProcess
  end
end
