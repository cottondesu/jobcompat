require "optparse"
require_relative "limits"

module Jobcompat
  class CLI
    def self.start(args, stdout: $stdout, stderr: $stderr, directory: Dir.pwd)
      new(args, stdout, stderr, directory).run
    end

    def initialize(args, stdout, stderr, directory)
      @args, @stdout, @stderr, @directory = args.dup, stdout, stderr, directory
      @base, @head, @format, @config_path = nil, "HEAD", "text", nil
      @explain = @gate = false
      @base_sha = @head_sha = @loaded_config = nil
    end

    def run
      return help if @args.empty? || %w[-h --help].include?(@args.first)
      return version if @args == ["--version"]
      raise Error.config("Unknown command: #{@args.first}") unless @args.shift == "check"
      parser = OptionParser.new do |options|
        options.banner = "Usage: jobcompat check --base REF [options]"
        options.on("--base REF", "Base commit-ish (required)") { |value| @base = value }
        options.on("--head REF", "Head commit-ish (default HEAD)") { |value| @head = value }
        options.on("--format FORMAT", "text or json") { |value| @format = value }
        options.on("--config PATH", "Config YAML path") { |value| @config_path = value }
        options.on("--gate", "Protected gate: take the policy from the base commit only") { @gate = true }
        options.on("--explain", "Explain the evidence behind each finding (text only)") { @explain = true }
        options.on("-h", "--help", "Show help") { @stdout.puts(options); return 0 }
      end
      parser.parse!(@args)
      raise Error.config("Unexpected arguments: #{@args.join(' ')}") unless @args.empty?
      raise Error.config("--base is required") unless @base && !@base.empty?
      raise Error.config("--format must be text or json") unless %w[text json].include?(@format)
      raise Error.config("--explain is supported only with --format text") if @explain && @format != "text"
      raise Error.config("--gate cannot be combined with --config") if @gate && @config_path
      budget = Budget.new
      repository = GitRepository.new(@directory, budget:)
      @base_sha = repository.resolve(@base, "base")
      config = Config.load(repository:, base_sha: @base_sha, explicit: @config_path, invocation_dir: @directory, budget:)
      @loaded_config = config.display_path
      policy = gate_policy(config)
      @head_sha = repository.resolve(@head, "head")
      builder = SnapshotBuilder.new(repository, config, budget:)
      snapshots = {}
      parse_diagnostics = []
      parse_errors = []
      [["base", @base, @base_sha], ["head", @head, @head_sha]].each do |label, ref, sha|
        begin
          snapshots[label] = builder.build(label, ref, sha)
        rescue Error => error
          raise unless error.category == "parse_error"
          details = error.diagnostics || [{category: error.category, message: error.message, location: error.location}]
          details.pop if error.omitted_diagnostics.positive?
          parse_diagnostics.concat(details)
          parse_errors << error
        end
      end
      unless parse_errors.empty?
        parse_diagnostics.sort_by! do |item|
          location = item[:location] || {}
          [location.fetch(:revision, ""), location.fetch(:path, ""), location.fetch(:line, 0), location.fetch(:column, 0), item[:message]]
        end
        raise Error.syntax(parse_diagnostics, parse_errors)
      end
      base = snapshots.fetch("base")
      head = snapshots.fetch("head")
      engine = Engine.new(base, head, budget:)
      requests = engine.presence_requests
      head.check_presence(requests["head"], repository, config, budget:, gate: @gate)
      base.check_presence(requests["base"], repository, config, budget:, gate: @gate)
      result = engine.evaluate(with_explanations: @explain)
      findings, suppressions = config.suppressions(result[:findings])
      summary = {
        errors: findings.count { |item| item[:severity] == "error" }, warnings: findings.count { |item| item[:severity] == "warning" },
        suppressed: suppressions.sum { |item| item[:finding_count] },
        files_scanned: {base: base.files_scanned, head: head.files_scanned},
        workers: {base: base.workers.length, head: head.workers.length},
        enqueue_calls: {base: base.calls.length, head: head.calls.length,
                        unknown: engine.calls.values.flatten.count { |call| call[:reason] }}
      }
      completed = envelope("completed", findings, suppressions, result[:workers], [], summary)
      output = if @format == "json"
        Formatter.json(completed, budget:)
      else
        Formatter.text(completed, explanations: @explain ? result[:explanations] : nil, policy: policy, budget:)
      end
      @stdout.write(output)
      summary[:errors].positive? ? 1 : 0
    rescue OptionParser::ParseError => error
      failure(Error.config(error.message))
    rescue Error => error
      failure(error)
    rescue StandardError
      failure(Error.internal("Internal analysis error."))
    end

    private

    def help
      @stdout.puts("jobcompat #{VERSION}\nUsage: jobcompat check --base REF [options]\n       jobcompat --help\n       jobcompat --version")
      0
    end

    def version
      @stdout.puts("jobcompat #{VERSION}")
      0
    end

    def gate_policy(config)
      return unless @gate
      if config.display_path
        "Policy: #{config.display_path}"
      else
        "Policy: built-in defaults (.jobcompat.yml absent at #{@base_sha})"
      end
    end

    REFERENCE_LIMIT_BYTES = 256
    REFERENCE_OMITTED = "[reference omitted: output limit]"
    private_constant :REFERENCE_LIMIT_BYTES, :REFERENCE_OMITTED

    def failure(error)
      diagnostics = error.diagnostics || [{category: error.category, message: error.message, location: error.location}]
      write_failure(diagnostics)
    rescue Error => overflow
      raise unless overflow.category == "resource_limit"

      write_bounded_failure(overflow)
    end

    def write_failure(diagnostics)
      envelope = envelope("failed", [], [], [], diagnostics, nil)
      output = @format == "json" ? Formatter.json(envelope) : Formatter.text(envelope)
      (@format == "json" ? @stdout : @stderr).write(output)
      2
    end

    def write_bounded_failure(overflow)
      diagnostics = [{category: "resource_limit", message: overflow.message, location: overflow.location}]
      envelope = envelope("failed", [], [], [], diagnostics, nil, bounded: true)
      output = @format == "json" ? Formatter.json(envelope) : Formatter.text(envelope)
      (@format == "json" ? @stdout : @stderr).write(output)
      2
    rescue Error => final
      raise unless final.category == "resource_limit"

      2
    end

    def envelope(status, findings, suppressions, workers, diagnostics, summary, bounded: false)
      {schema_version: 3, tool: {name: "jobcompat", version: VERSION}, status: status,
       comparison: {deployment_model: "rolling", base: {ref: bounded_reference(@base, bounded), sha: @base_sha},
                    head: {ref: bounded_reference(@head, bounded), sha: @head_sha}},
       configuration: {path: bounded_reference(@loaded_config, bounded)}, findings: findings, suppressions: suppressions,
       workers: workers, diagnostics: diagnostics, summary: summary}
    end

    def bounded_reference(value, bounded)
      return value unless bounded && value && value.bytesize > REFERENCE_LIMIT_BYTES

      REFERENCE_OMITTED
    end
  end
end
