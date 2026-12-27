# frozen_string_literal: true

require "psych"
require "psych/handler"
require "psych/parser"
require_relative "canonical_worker_name"
require_relative "limits"

module Jobcompat
  class Config
    DEFAULT_INCLUDE = ["**/*.rb"].freeze
    DEFAULT_EXCLUDE = %w[
      vendor/**
      tmp/**
      log/**
      coverage/**
      .bundle/**
      test/**
      spec/**
      features/**
      examples/**
    ].freeze
    RULES = %w[JC001 JC002 JC003 JC004 JC005 JC006 JC007].freeze
    GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH
    POLICY_PATH = ".jobcompat.yml"
    REGULAR_FILE_MODES = %w[100644 100755].freeze
    UNSUPPORTED_OPEN_MESSAGE = "Safe config file opening is not supported on this platform."
    READ_FAILURE_MESSAGE = "Invalid config: could not read the config file"

    attr_reader :includes, :excludes, :ignore, :display_path, :budget

    def self.defaults(budget: Budget.new)
      new(DEFAULT_INCLUDE, DEFAULT_EXCLUDE, [], nil, budget:)
    end

    # Normal invocations take the policy from the base commit; only an explicit
    # --config path reads the working tree (callers decide which mode applies).
    def self.load(repository:, base_sha:, explicit: nil, invocation_dir: Dir.pwd, budget: Budget.new)
      if explicit
        path = File.expand_path(explicit, invocation_dir)
        # The repository's own policy file keeps its conventional display path;
        # any other explicit file displays its expanded path (v0.3.1 contract).
        display = repository && File.identical?(path, File.join(repository.root, POLICY_PATH)) ? POLICY_PATH : path
        return from_source(read_file(path, budget), display, budget:)
      end

      entry = repository.policy_entry(base_sha)
      return defaults(budget:) unless entry

      unless REGULAR_FILE_MODES.include?(entry[:mode]) && entry[:type] == "blob"
        raise Error.config("Base commit configuration is not a regular file: #{POLICY_PATH}")
      end
      unless entry[:size].is_a?(Integer) && entry[:size] >= 0 && GitRepository::COMMIT_SHA.match?(entry[:oid].to_s)
        raise Error.git("Git tree contains an unavailable blob.")
      end

      budget.admit(:config_bytes, entry[:size])
      source = repository.policy_blob(entry)
      from_source(source, "git:#{base_sha}:#{POLICY_PATH}", budget:)
    end

    # Opens exactly once, checks the opened descriptor, and never reads past the
    # size limit. Symlinks are rejected regardless of their target.
    def self.read_file(path, budget)
      raise Error.config(UNSUPPORTED_OPEN_MESSAGE) unless File.const_defined?(:NOFOLLOW) && File.const_defined?(:NONBLOCK)

      io = nil
      begin
        io = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK)
        stat = io.stat
        raise Error.config("Config file is not a readable file: #{path}") unless stat.file?
        budget.admit(:config_bytes, stat.size)
        data = io.read(budget.limit(:config_bytes) + 1) || ""
        budget.admit(:config_bytes, data.bytesize)
        data
      rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ELOOP
        raise Error.config("Config file is not a readable file: #{path}")
      rescue SystemCallError
        raise Error.config(READ_FAILURE_MESSAGE)
      ensure
        io&.close
      end
    end

    def self.from_source(source, display_path, budget: Budget.new)
      budget.admit(:config_bytes, source.bytesize)
      Psych::Parser.new(YamlStructure.new(budget)).parse(source)
      document = Psych.safe_load(source, permitted_classes: [], permitted_symbols: [], aliases: false)
      validate(document, display_path, budget:)
    rescue Psych::SyntaxError => error
      raise Error.config("Invalid config: malformed YAML at line #{error.line}, column #{error.column}")
    rescue Psych::DisallowedClass
      raise Error.config("Invalid config: unsupported YAML tag or class")
    rescue Psych::BadAlias
      raise Error.config("Invalid config: YAML aliases are not allowed")
    rescue Psych::Exception
      raise Error.config("Invalid config: unsupported YAML construct")
    rescue EncodingError
      raise Error.config("Invalid config: invalid text encoding")
    rescue SystemCallError
      raise Error.config(READ_FAILURE_MESSAGE)
    end

    def self.validate(data, display_path, budget: Budget.new)
      fields!(data, %w[version scan ignore], "config")
      raise Error.new("version must be integer 1", category: "config_error") unless data["version"] == 1 && Integer === data["version"]

      scan = data.fetch("scan", {})
      fields!(scan, %w[include exclude], "scan")
      includes = scan.fetch("include", DEFAULT_INCLUDE)
      excludes = scan.fetch("exclude", DEFAULT_EXCLUDE)
      array!(includes, "scan.include", empty: false)
      array!(excludes, "scan.exclude", empty: true)
      budget.admit(:globs_total, includes.length + excludes.length)
      includes.each_with_index { |pattern, index| glob!(pattern, "scan.include", index, budget) }
      excludes.each_with_index { |pattern, index| glob!(pattern, "scan.exclude", index, budget) }

      ignore = data.fetch("ignore", [])
      raise Error.new("ignore must be an array", category: "config_error") unless Array === ignore
      budget.admit(:ignore_entries, ignore.length)
      seen = {}
      ignore.each_with_index do |item, index|
        fields!(item, %w[rule worker reason], "ignore[#{index}]")
        unless item.keys.sort == %w[reason rule worker]
          raise Error.new("ignore[#{index}] must have rule, worker, reason", category: "config_error")
        end
        raise Error.new("ignore[#{index}].rule is invalid", category: "config_error") unless RULES.include?(item["rule"])
        raise Error.new("ignore[#{index}].worker is invalid", category: "config_error") unless CanonicalWorkerName.parse(item["worker"], budget:)
        reason = item["reason"]
        raise Error.new("ignore[#{index}].reason must be non-blank", category: "config_error") unless reason.is_a?(String) && !reason.strip.empty?

        key = [item["rule"], item["worker"]]
        if seen.key?(key)
          raise Error.new("ignore[#{index}] duplicates ignore[#{seen[key]}]", category: "config_error")
        end
        seen[key] = index
      end

      new(includes, excludes, ignore, display_path, budget:)
    end

    def self.fields!(value, allowed, label)
      raise Error.new("#{label} must be a mapping", category: "config_error") unless Hash === value

      unknown = value.keys - allowed
      raise Error.new("#{label} has unknown keys (#{unknown.length})", category: "config_error") unless unknown.empty?
    end

    def self.array!(value, label, empty:)
      raise Error.new("#{label} must be #{empty ? 'an array' : 'a non-empty array'}", category: "config_error") unless Array === value && (empty || !value.empty?)
    end

    def self.glob!(pattern, label, index, budget)
      budget.admit(:glob_bytes, pattern.bytesize) if String === pattern
      valid = String === pattern && !pattern.empty? && !pattern.start_with?("/") && !pattern.include?("\0") && !pattern.split("/").include?("..")
      raise Error.new("#{label}[#{index}] is not a repository-relative glob", category: "config_error") unless valid
    end

    # Counts YAML events and nesting before any object is built so that deeply
    # nested or event-heavy documents are rejected within fixed limits.
    class YamlStructure < Psych::Handler
      def initialize(budget)
        super()
        @budget = budget
        @depth = 0
      end

      def start_document(version, tag_directives, implicit)
        @budget.charge(:yaml_events)
      end

      def end_document(implicit)
        @budget.charge(:yaml_events)
      end

      def start_sequence(anchor, tag, implicit, style)
        @budget.charge(:yaml_events)
        @depth += 1
        @budget.admit(:yaml_depth, @depth)
      end

      def end_sequence
        @budget.charge(:yaml_events)
        @depth -= 1
      end

      def start_mapping(anchor, tag, implicit, style)
        @budget.charge(:yaml_events)
        @depth += 1
        @budget.admit(:yaml_depth, @depth)
      end

      def end_mapping
        @budget.charge(:yaml_events)
        @depth -= 1
      end

      def scalar(value, anchor, tag, plain, quoted, style)
        @budget.charge(:yaml_events)
      end

      def alias(anchor)
        @budget.charge(:yaml_events)
      end
    end

    def initialize(includes, excludes, ignore, display_path, budget: Budget.new)
      @includes = includes.freeze
      @excludes = excludes.freeze
      @ignore = ignore.freeze
      @display_path = display_path
      @budget = budget
    end

    def scan?(path)
      @budget.charge(:work, @includes.length + @excludes.length)
      @includes.any? { |glob| File.fnmatch?(glob, path, GLOB_FLAGS) } &&
        @excludes.none? { |glob| File.fnmatch?(glob, path, GLOB_FLAGS) }
    end

    def suppressions(findings)
      matched = []
      remaining = findings.reject do |finding|
        entry = @ignore.find { |item| item["rule"] == finding[:rule_id] && item["worker"] == finding[:worker] }
        next false unless entry
        record = matched.find { |item| item[:rule_id] == entry["rule"] && item[:worker] == entry["worker"] }
        record ? record[:finding_count] += 1 : matched << {rule_id: entry["rule"], worker: entry["worker"], reason: entry["reason"], finding_count: 1}
        true
      end
      [remaining, matched.sort_by { |item| [item[:rule_id], item[:worker]] }]
    end
  end
end
