require "prism"
require_relative "canonical_worker_name"
require_relative "aliases"
require_relative "limits"

module Jobcompat
  Location = Data.define(:revision, :path, :line, :column, :role, :excerpt) do
    def as_json
      {revision: revision, path: path, line: line, column: column, role: role}
    end
  end
  Contract = Data.define(:name, :min_arity, :max_arity, :signature_kind, :signature, :unknown_reason, :locations, :declaration_locations, :fingerprint_parts) do
    def known? = unknown_reason.nil?
    def accepts?(arity) = known? && arity >= min_arity && (max_arity.nil? || arity <= max_arity)
    def superset_of?(other)
      known? && other.known? && min_arity <= other.min_arity && (max_arity.nil? || (!other.max_arity.nil? && other.max_arity <= max_arity))
    end
    def display_range = max_arity.nil? ? "#{min_arity}..∞" : (min_arity == max_arity ? min_arity.to_s : "#{min_arity}..#{max_arity}")
    def as_json
      {status: known? ? "known" : "unknown", min_arity: min_arity, max_arity: max_arity, variadic: known? ? max_arity.nil? : nil,
       signature_kind: signature_kind, signature: signature, unknown_reason: unknown_reason}
    end
  end
  Call = Data.define(:revision, :path, :location, :receiver, :resolution_mode, :root, :namespace, :scope, :method, :arity, :unknown_reason, :fingerprint_parts)
  Unknown = Data.define(:revision, :kind, :reason, :worker, :locations, :fingerprint_parts)
  Fragment = Data.define(:name, :declaration, :includes, :include_tokens, :performs, :lexical_scope)
  Perform = Data.define(:location, :signature, :tokens, :required, :optional, :rest, :forwarding, :reason)

  # Orders fingerprint elements by their `inspect` text on the common work
  # ledger. The caller has already charged one unit per element for the list.
  module FingerprintOrder
    def self.call(parts, budget)
      # Fewer than two elements need no sort key, so none is ever walked.
      return parts if parts.length < 2

      # Each `[key, part]` pair, its list slot, and the result slot; then two
      # visits to every nested element and the bytes of every key.
      budget.retain(4 * parts.length)
      parts.each { |part| budget.reserve_inspect(part, work: :work) }
      pairs = parts.map { |part| [part.inspect, part] }
      pairs.sort! do |left, right|
        budget.charge(:work)
        left.first <=> right.first
      end
      pairs.map(&:last)
    end
  end

  class DefinedConstantIndex
    BUDGET = 67_108_864
    attr_reader :selected, :outside, :ambiguous, :unverified

    def initialize(budget: nil)
      @budget = budget
      @selected = Hash.new { |hash, key| hash[key] = [] }
      @outside = Hash.new { |hash, key| hash[key] = [] }
      @ambiguous = []
      @unverified = {}
    end

    def add(name, location, selected:, ambiguous: false, leaf: nil)
      if ambiguous
        @ambiguous << [leaf || leaf_name(name), location]
      else
        (selected ? @selected : @outside)[name] << location
      end
    end

    # One work unit per ambiguous entry is charged before the scan.
    def status(name, recognized: false)
      work(ambiguous.length + 1)
      return "recognized_worker" if recognized
      return "defined_unrecognized" unless selected.fetch(name, []).empty?
      return "outside_scan_scope" unless outside.fetch(name, []).empty?
      target_leaf = leaf_name(name)
      return "unverified" if unverified[name] || ambiguous.any? { |leaf, _| leaf == target_leaf }
      "absent"
    end

    # One work unit and one pair slot per stored location are charged before the lists are joined.
    def locations(name)
      selected_list = selected.fetch(name, [])
      outside_list = outside.fetch(name, [])
      count = selected_list.length + outside_list.length + ambiguous.length + 1
      work(count)
      @budget&.retain_pair(count)
      target_leaf = leaf_name(name)
      selected_list + outside_list + ambiguous.filter_map { |leaf, location| location if leaf == target_leaf } + [unverified[name]].compact
    end

    private

    def leaf_name(name)
      offset = name.b.rindex("::")
      offset ? name.byteslice(offset + 2, name.bytesize - offset - 2).force_encoding(name.encoding) : name
    end

    def work(units)
      @budget&.charge(:work, units)
    end
  end

  class RevisionSnapshot
    attr_reader :label, :ref, :sha, :workers, :aliases, :bindings, :calls, :unknowns, :index, :files_scanned, :tracked_ruby

    def initialize(label:, ref:, sha:, workers:, calls:, unknowns:, index:, files_scanned:, tracked_ruby:, aliases: {}, bindings: [])
      @label, @ref, @sha, @workers, @calls, @unknowns, @index, @files_scanned, @tracked_ruby = label, ref, sha, workers, calls, unknowns, index, files_scanned, tracked_ruby
      @aliases = aliases
      @bindings = bindings.group_by(&:name).freeze
    end

    # The contract a consumer sees for `name`. A derived contract and its
    # merged location lists are admitted as a pair fact and in logical slots
    # before any of them is built.
    def consumer(name, budget: nil)
      binding = aliases[name]
      return workers[name] unless binding
      return unless binding.resolved?
      terminal = workers.fetch(binding.target)
      slot_count = 11 + 4 * binding.locations.length + 2 * terminal.locations.length + 2 * terminal.declaration_locations.length
      budget&.fact_pair
      budget&.charge(:work, 2 * binding.locations.length + terminal.locations.length + terminal.declaration_locations.length)
      budget&.retain_pair(slot_count)
      terminal.with(name: name, locations: (binding.locations + terminal.locations).uniq,
                    declaration_locations: (binding.locations + terminal.declaration_locations).uniq,
                    fingerprint_parts: [binding.fingerprint_parts, terminal.fingerprint_parts])
    end

    def presence(name)
      binding = aliases[name]
      return binding.resolved? ? "resolved_alias" : "defined_unrecognized" if binding
      index.status(name, recognized: workers.key?(name))
    end

    def check_presence(names, repository, config, budget: Budget.new, gate: false)
      budget.open_revision(label)
      unresolved = names.select { |name| budget.charge(:work); presence(name) == "absent" }
      return if unresolved.empty?
      consumed = 0
      eligible = []
      budget_boundary = nil
      tracked_ruby.reject { |entry| config.scan?(entry.path) }.each do |entry|
        if consumed + entry.size > DefinedConstantIndex::BUDGET
          budget_boundary = entry
          break
        end
        consumed += entry.size
        eligible << entry
      end
      repository.each_blob(eligible) do |entry, bytes|
        budget.charge(:presence_bytes, bytes.bytesize)
        candidates = unresolved.select do |name|
          budget.charge(:work)
          offset = name.b.rindex("::")
          leaf = offset ? name.byteslice(offset + 2, name.bytesize - offset - 2).force_encoding(name.encoding) : name
          next true unless leaf.ascii_only?
          budget.charge(:search_bytes, bytes.bytesize)
          bytes.b.include?(leaf.b)
        end
        next if candidates.empty?
        begin
          Analyzer.new(label, entry.path, bytes, index: index, presence_only: true, budget: budget).analyze
        rescue Error => error
          raise unless error.category == "parse_error"
          candidates.each do |name|
            budget.fact
            budget.retain(8)
            index.unverified[name] = Location.new(label, entry.path, 1, 1, "worker_declaration", nil)
          end
        end
        unresolved.reject! { |name| !index.outside.fetch(name, []).empty? }
        :stop if unresolved.empty?
      end
      return unless budget_boundary
      if gate
        raise Error.resource_limit("Presence verification exceeds the #{DefinedConstantIndex::BUDGET}-byte budget for #{label}.") unless unresolved.empty?
        return
      end
      unresolved.each do |name|
        next if index.unverified[name]
        budget.fact
        budget.retain(8)
        index.unverified[name] = Location.new(label, budget_boundary.path, 1, 1, "worker_declaration", nil)
      end
    end
  end

  class Analyzer
    SIMPLE_CONSTANT_BINDINGS = [Prism::ConstantWriteNode, Prism::ConstantOrWriteNode,
                                Prism::ConstantAndWriteNode, Prism::ConstantOperatorWriteNode,
                                Prism::ConstantTargetNode].freeze
    PATH_CONSTANT_BINDINGS = [Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode,
                              Prism::ConstantPathAndWriteNode, Prism::ConstantPathOperatorWriteNode,
                              Prism::ConstantPathTargetNode].freeze
    SIDEKIQ_INCLUDES = [%w[Sidekiq Job].freeze, %w[Sidekiq Worker].freeze].freeze
    CALL_METHODS = {
      push: "push",
      push_bulk: "push_bulk",
      perform_async: "perform_async",
      perform_in: "perform_in",
      perform_at: "perform_at",
      perform_bulk: "perform_bulk"
    }.freeze
    attr_reader :fragments, :calls, :unknowns, :bindings, :alias_candidates, :ambiguous_bindings

    def initialize(revision, path, source, index:, presence_only: false, budget: Budget.new)
      @revision, @path, @source, @index, @presence_only, @budget = revision, path, source, index, presence_only, budget
      @fragments, @calls, @unknowns = [], [], []
      @bindings, @alias_candidates, @ambiguous_bindings = [], [], []
      @depth = 0
      @source_bytes = @source.encoding == Encoding::BINARY ? @source : @source.b
      budget.reset_file
    end

    def analyze
      result = Prism.parse(@source, filepath: @path)
      @source_encoding = result.source.encoding
      unless result.errors.empty?
        shown = result.errors.first(@budget.remaining(:syntax_diagnostics))
        @budget.charge(:syntax_diagnostics, shown.length) unless shown.empty?
        omitted = result.errors.length - shown.length
        diagnostics = shown.map do |error|
          {category: "parse_error", message: "#{@path}:#{error.location.start_line}:#{error.message}",
           location: diagnostic_location(error.location.start_line, error.location.start_column + 1)}
        end
        first = result.errors[shown.length]
        overflow = first && diagnostic_location(first.location.start_line, first.location.start_column + 1)
        message = diagnostics.first&.fetch(:message) || "#{@path}: syntax diagnostics limit reached; #{omitted} further diagnostics omitted"
        raise Error.new(message, category: "parse_error", location: diagnostics.first&.fetch(:location) || overflow, diagnostics: diagnostics,
                        omitted_diagnostics: omitted, overflow_location: overflow)
      end
      walk(result.value, [], [], nil, true)
      self
    rescue SystemStackError
      raise Error.internal("Internal analysis error.")
    end

    private

    # Resolves the name a constant node declares. Every step, unwrapping
    # parentheses and following a constant path towards its root, is one
    # visit of the walk budget and is charged before it is taken.
    def constant(node, depth = 1)
      node, depth = unwrap(node, depth)
      case node
      when Prism::ConstantReadNode then [[encode_segment(node.name)], false]
      when Prism::ConstantPathNode, Prism::ConstantPathTargetNode
        if node.parent.nil?
          [[encode_segment(node.name)], true]
        else
          parent = constant(node.parent, depth + 1)
          return unless parent

          parent[0] << encode_segment(node.name)
          parent
        end
      end
    end

    def encode_segment(sym)
      raw = sym.name
      return raw if raw.encoding == Encoding::UTF_8 || raw.ascii_only?

      bound = utf8_bound(raw.bytesize)
      @budget.reserve(bound)
      encoded = raw.encode(Encoding::UTF_8)
      @budget.reserve(encoded.bytesize - bound) if encoded.bytesize > bound
      encoded
    end

    def segments_bytes(segments, prefix = nil)
      total = segments.sum(&:bytesize) + 2 * (segments.length - 1)
      prefix ? prefix.bytesize + 2 + total : total
    end

    def join_utf8_segments(segments, prefix = nil)
      out = (+"").force_encoding(Encoding::UTF_8)
      if prefix
        out << prefix
        out << "::"
      end
      segments.each_with_index do |segment, index|
        out << "::" if index.positive?
        out << segment
      end
      out
    end

    def copy_utf8(raw)
      out = (+"").force_encoding(Encoding::UTF_8)
      out << raw
    end

    # Removes the parentheses around a single statement. Every step is one
    # visit of the walk budget and is charged before it is taken.
    def unwrap_parentheses(node, depth = 1)
      unwrap(node, depth).first
    end

    def unwrap(node, depth)
      visit(depth)
      while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.one?
        depth += 1
        visit(depth)
        node = node.body.body.first
      end
      [node, depth]
    end

    def visit(depth)
      @budget.charge(:walk_visits)
      @budget.charge(:work)
      @budget.admit(:ast_depth, @depth + depth)
    end

    # Lexes one source location into its significant tokens. The location's
    # length is charged before the slice is taken, and every token pair and
    # its text are reserved before they are stored.
    def normalize(location)
      charge_lex(location.length)
      lex(location.slice)
    end

    def lex(source)
      tokens = []
      Prism.lex(source).value.each do |pair|
        token = pair.first
        next if %i[COMMENT EOF IGNORED_NEWLINE NEWLINE].include?(token.type)

        @budget.retain(2, token.value)
        tokens << [token.type, token.value]
      end
      tokens
    end

    def charge_lex(length)
      @budget.charge(:lex_bytes_file, length)
      @budget.charge(:lex_bytes, length)
    end

    def retain(slots, *strings)
      @budget.fact
      @budget.retain(slots, *strings)
    end

    def walk(node, namespace, scope, statement, alias_context = false, alias_statement = nil)
      return unless node.is_a?(Prism::Node)
      @budget.charge(:walk_visits)
      @budget.charge(:work)
      @budget.admit(:ast_depth, @depth + 1)
      @depth += 1
      case node
      when Prism::ProgramNode
        walk(node.statements, namespace, scope, nil, alias_context)
      when Prism::StatementsNode
        node.body.each { |child| walk(child, namespace, scope, child, alias_context, alias_context ? child : (alias_statement || child)) }
      when Prism::ClassNode, Prism::ModuleNode
        resolved = constant(node.constant_path)
        name_bytes, valid, prefix = declaration_plan(resolved, namespace)
        name = nil
        location = nil
        if name_bytes
          # The index entry, its declared name text, and its location are reserved before they exist.
          raw_leaf = resolved.first.last
          extra_leaf_bytes = (!valid && resolved.first.length > 1) ? raw_leaf.bytesize : 0
          retain(7)
          @budget.reserve(name_bytes + extra_leaf_bytes)
          name = join_utf8_segments(resolved.first, prefix)
          index_leaf = if valid
                         nil
                       elsif resolved.first.length == 1
                         name
                       else
                         copy_utf8(raw_leaf)
                       end
          location = loc(node, "worker_declaration")
          @index.add(name, location, selected: !@presence_only, ambiguous: !valid, leaf: index_leaf)
        end
        if name && !@presence_only
          retain(7)
          location ||= loc(node, "worker_declaration")
          parts = [scope, normalize(node.constant_path.location), node.class.name]
          @bindings << ConstantBinding.new(name, "declaration", location, parts)
        end
        if !name && node.constant_path.is_a?(Prism::ConstantPathNode)
          retain(7)
          leaf_seg = encode_segment(node.constant_path.name)
          @budget.reserve(leaf_seg.bytesize)
          leaf = copy_utf8(leaf_seg)
          location ||= loc(node, "worker_declaration")
          @index.add(leaf, location, selected: !@presence_only, ambiguous: true, leaf: leaf)
        end
        unless valid || @presence_only
          if name
            raw_leaf = resolved.first.last
            retain(7)
            @budget.reserve(raw_leaf.bytesize)
            leaf = copy_utf8(raw_leaf)
          else
            retain(7)
            leaf_seg = encode_segment(node.constant_path.name)
            @budget.reserve(leaf_seg.bytesize)
            leaf = copy_utf8(leaf_seg)
          end
          location ||= loc(node, "worker_declaration")
          parts = [scope, normalize(node.constant_path.location), node.class.name]
          @ambiguous_bindings << ConstantBinding.new(leaf, "declaration", location, parts)
        end
        # The scopes handed to the body are new arrays; they are reserved
        # before they are built.
        @budget.reserve(8 * (scope.length + namespace.to_a.length + 2))
        new_scope = scope + [name || "<unsupported_class>"]
        if node.is_a?(Prism::ClassNode) && valid && !@presence_only
          body = node.body.is_a?(Prism::StatementsNode) ? node.body.body : []
          include_nodes = body.select { |child| sidekiq_include?(child) }
          performs = body.select { |child| child.is_a?(Prism::DefNode) && child.receiver.nil? && child.name == :perform }
          # The fragment itself, each retained include record, and each Perform
          # record are charged individually as facts before they are built.
          retain(8 + include_nodes.length * 2 + performs.length)
          location ||= loc(node, "worker_declaration")
          includes = []
          include_tokens = []
          include_nodes.each do |child|
            retain(2)
            includes << loc(child, "worker_declaration")
            include_tokens << normalize(child.location)
          end
          records = performs.map { |perform| perform_fact(perform) }
          @fragments << Fragment.new(name, location, includes, include_tokens, records, new_scope)
        elsif node.is_a?(Prism::ClassNode) && !valid && !@presence_only && node.body.is_a?(Prism::StatementsNode) && node.body.body.any? { |child| sidekiq_include?(child) }
          include_nodes = node.body.body.select { |child| sidekiq_include?(child) }
          retain(12 + include_nodes.length * 4)
          include_tokens = include_nodes.map { |child| normalize(child.location) }
          @budget.charge(:work, include_tokens.length)
          include_tokens = FingerprintOrder.call(include_tokens, @budget)
          location ||= loc(node, "worker_declaration")
          include_locations = include_nodes.map { |child| loc(child, "worker_declaration") }
          const_tokens = normalize(node.constant_path.location)
          @unknowns << Unknown.new(@revision, "worker_identity", "unsupported_constant_path", nil,
                                   [location] + include_locations,
                                   [@path, new_scope, const_tokens, include_tokens])
        end
        child_namespace = valid && namespace ? namespace + [name] : nil
        walk(node.superclass, namespace, scope, statement, false, alias_statement) if node.is_a?(Prism::ClassNode) && node.superclass
        body_context = alias_context && node.equal?(statement) && valid
        walk(node.body, child_namespace, new_scope, nil, body_context, body_context ? nil : alias_statement) if node.body
      when Prism::DefNode
        method_seg = encode_segment(node.name)
        @budget.reserve(8 * (scope.length + 3) + method_seg.bytesize)
        method_name = copy_utf8(method_seg)
        method_scope = node.receiver ? [normalize(node.receiver.location), method_name] : method_name
        child_scope = scope + [method_scope]
        walk(node.receiver, namespace, scope, statement, false, alias_statement) if node.receiver
        walk(node.parameters, namespace, child_scope, node.parameters, false, alias_statement) if node.parameters
        walk(node.body, namespace, child_scope, nil, false, alias_statement) if node.body
      when Prism::SingletonClassNode
        walk(node.expression, namespace, scope, statement, false, alias_statement)
        @budget.reserve(8 * (scope.length + 3))
        singleton_scope = scope + [["singleton_class", normalize(node.expression.location)]]
        walk(node.body, namespace, singleton_scope, nil, false, alias_statement) if node.body
      when Prism::CallNode
        extract_call(node, namespace, scope, statement) unless @presence_only
        node.compact_child_nodes.each { |child| walk(child, namespace, scope, statement, false, alias_statement || statement) }
      else
        constant_write(node, namespace, scope, alias_statement || statement, alias_context && node.equal?(statement)) if SIMPLE_CONSTANT_BINDINGS.any? { |type| node.is_a?(type) } || PATH_CONSTANT_BINDINGS.any? { |type| node.is_a?(type) }
        node.compact_child_nodes.each { |child| walk(child, namespace, scope, statement, false, alias_statement || statement) }
      end
    ensure
      @depth -= 1
    end

    def declaration_plan(constant, namespace)
      return [nil, false, nil] unless constant

      segments, rooted = constant
      return [segments_bytes(segments), false, nil] if namespace.nil? && !rooted
      return [segments_bytes(segments), false, nil] if segments.length > 1 && !rooted && !namespace.empty?

      prefix = (rooted || segments.length > 1 || namespace.empty?) ? nil : namespace.last
      [segments_bytes(segments, prefix), true, prefix]
    end

    def constant_write(node, namespace, scope, statement, alias_context)
      location = nil
      name = nil
      valid = false
      leaf_for_ambiguous = nil
      if SIMPLE_CONSTANT_BINDINGS.any? { |type| node.is_a?(type) }
        outer = (namespace.nil? || namespace.empty?) ? nil : namespace.last
        valid = !namespace.nil?
        retain(7)
        leaf_seg = encode_segment(node.name)
        name_bytes = (outer ? outer.bytesize + 2 : 0) + leaf_seg.bytesize
        @budget.reserve(name_bytes)
        name = outer ? join_utf8_segments([leaf_seg], outer) : copy_utf8(leaf_seg)
        leaf_for_ambiguous = leaf_seg
        location = loc(node, "worker_declaration")
        @index.add(name, location, selected: !@presence_only, ambiguous: namespace.nil?, leaf: valid ? nil : name)
      else
        target = node.is_a?(Prism::ConstantPathTargetNode) ? node : node.target
        resolved = constant(target)
        name_bytes, valid, prefix = declaration_plan(resolved, namespace)
        if name_bytes
          raw_leaf = resolved.first.last
          extra_leaf_bytes = (!valid && resolved.first.length > 1) ? raw_leaf.bytesize : 0
          retain(7)
          @budget.reserve(name_bytes + extra_leaf_bytes)
          name = join_utf8_segments(resolved.first, prefix)
          leaf_for_ambiguous = raw_leaf
          index_leaf = if valid
                         nil
                       elsif resolved.first.length == 1
                         name
                       else
                         copy_utf8(raw_leaf)
                       end
          location = loc(node, "worker_declaration")
          @index.add(name, location, selected: !@presence_only, ambiguous: !valid, leaf: index_leaf)
        elsif target.is_a?(Prism::ConstantPathNode) || target.is_a?(Prism::ConstantPathTargetNode)
          retain(7)
          leaf_seg = encode_segment(target.name)
          @budget.reserve(leaf_seg.bytesize)
          index_leaf = copy_utf8(leaf_seg)
          leaf_for_ambiguous = leaf_seg
          location = loc(node, "worker_declaration")
          @index.add(index_leaf, location, selected: !@presence_only, ambiguous: true, leaf: index_leaf)
        end
      end
      return if @presence_only
      unless valid
        retain(7)
        raw_ambiguous = leaf_for_ambiguous || encode_segment(target.name)
        @budget.reserve(raw_ambiguous.bytesize)
        ambiguous_leaf = copy_utf8(raw_ambiguous)
        location ||= loc(node, "worker_declaration")
        ambiguous_parts = [scope, normalize(node.location), normalize((statement || node).location)]
        @ambiguous_bindings << ConstantBinding.new(ambiguous_leaf, "write", location, ambiguous_parts)
      end
      return if name.nil?
      plain = node.is_a?(Prism::ConstantWriteNode) || node.is_a?(Prism::ConstantPathWriteNode)
      reference = constant(node.value) if node.respond_to?(:value)
      supported = plain && valid && alias_context && reference &&
                  (reference.last || reference.first.length == 1 || namespace.empty?)
      # The ConstantBinding record, its four fingerprint parts, and any retained
      # reference segment slots are charged before parts or record exists.
      retain(11 + (reference ? reference.first.length : 0))
      location ||= loc(node, "worker_declaration")
      parts = [scope, normalize(node.location), normalize((statement || node).location), reference]
      @bindings << ConstantBinding.new(name, "write", location, parts)
      reference_bytes = reference ? segments_bytes(reference.first) : 0
      retain(8)
      @budget.reserve(reference_bytes)
      reference_name = reference && join_utf8_segments(reference.first)
      @alias_candidates << AliasCandidate.new(name, reference_name, reference && reference.last,
                                              namespace, !!supported, location, parts)
    end

    def sidekiq_include?(node)
      return false unless node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :include
      (node.arguments&.arguments || []).any? do |arg|
        resolved = constant(arg)
        resolved && SIDEKIQ_INCLUDES.include?(resolved[0])
      end
    end

    def utf8_bound(length)
      return 0 if length <= 0

      @source_encoding == Encoding::UTF_8 || @source_encoding == Encoding::US_ASCII ? length : length * 4
    end

    def signature(node)
      finish = node.rparen_loc ? node.rparen_loc.end_offset : (node.parameters ? node.parameters.location.end_offset : node.name_loc.end_offset)
      bound = utf8_bound(finish - node.location.start_offset)
      # The header and any UTF-8 transcoding expansion are reserved before its
      # bytes are copied out of the source.
      @budget.reserve(bound)
      header = @source.byteslice(node.location.start_offset...finish).to_s.force_encoding(@source_encoding).strip
      encoded = header.gsub(/\Adef\s+/, "").encode(Encoding::UTF_8)
      @budget.reserve(encoded.bytesize - bound) if encoded.bytesize > bound
      encoded
    end

    # The facts SnapshotBuilder needs from one perform definition: where it
    # is, its signature and tokens, and the shape of its parameters. Nothing
    # else of the node outlives the analysis of its file.
    def perform_fact(node)
      retain(10)
      params = node.parameters
      reason = if params && !params.is_a?(Prism::ParametersNode)
                 "unsupported_parameters"
               elsif params && (!params.keywords.empty? || (params.keyword_rest && !params.keyword_rest.is_a?(Prism::ForwardingParameterNode)))
                 "keyword_parameters"
               end
      forwarding = !!(params && params.keyword_rest.is_a?(Prism::ForwardingParameterNode))
      header = signature(node)
      charge_lex(header.bytesize)
      Perform.new(loc(node, "consumer"), header, lex(header),
                  params ? params.requireds.length + params.posts.length : 0, params ? params.optionals.length : 0,
                  !!(params && (params.rest || forwarding)), forwarding, reason)
    end

    def extract_call(node, namespace, scope, statement)
      method = CALL_METHODS[node.name]
      return unless method

      if (method == "push" || method == "push_bulk") && sidekiq_client?(node.receiver)
        extract_client_call(node, namespace, scope, statement, method)
        return
      end
      return unless %w[perform_async perform_in perform_at perform_bulk].include?(method)
      receiver = unwrap_parentheses(node.receiver)
      set_call = receiver if receiver.is_a?(Prism::CallNode) && receiver.name == :set
      receiver = set_call.receiver if set_call
      resolved = constant(receiver)
      safe = node.call_operator_loc&.slice == "&." || set_call&.call_operator_loc&.slice == "&."
      arguments = node.arguments&.arguments || []
      if method == "perform_bulk"
        extract_worker_bulk(node, namespace, scope, statement, method, receiver, resolved, safe, arguments)
        return
      end
      reason = if arguments.any? { |arg| arg.is_a?(Prism::SplatNode) }
                 "splat_arguments"
               elsif arguments.any? { |arg| arg.is_a?(Prism::ForwardingArgumentsNode) }
                 "forwarded_arguments"
               elsif method != "perform_async" && arguments.empty?
                 "missing_schedule_argument"
               elsif resolved.nil? && !receiver.is_a?(Prism::ConstantPathNode)
                 "dynamic_receiver"
               elsif resolved.nil?
                 "unsupported_constant_path"
               elsif safe
                 "safe_navigation_receiver"
               end
      arity = reason && %w[splat_arguments forwarded_arguments missing_schedule_argument].include?(reason) ? nil : arguments.length - (method == "perform_async" ? 0 : 1)
      emit_call(node, namespace, scope, statement, method, resolved&.first, "lexical_constant", resolved&.last, arity, reason)
    end

    def extract_worker_bulk(node, namespace, scope, statement, method, receiver_node, resolved, safe, arguments)
      reason = if safe
                 "safe_navigation_receiver"
               elsif resolved.nil? && !receiver_node.is_a?(Prism::ConstantPathNode)
                 "dynamic_receiver"
               elsif resolved.nil?
                 "unsupported_constant_path"
               elsif arguments.empty?
                 "dynamic_bulk_arguments"
               elsif arguments.drop(1).any? { |arg| !arg.is_a?(Prism::KeywordHashNode) || arg.elements.any? { |element| element.is_a?(Prism::AssocSplatNode) } }
                 "dynamic_bulk_options"
               end
      receiver_segments = resolved&.first
      if reason
        emit_call(node, namespace, scope, statement, method, receiver_segments, "lexical_constant", resolved&.last, nil, reason)
        return
      end
      arities, unknown = extract_bulk_arities(arguments.first)
      built_receiver = nil
      arities.each do |arity|
        built_receiver = emit_call(node, namespace, scope, statement, method, built_receiver || receiver_segments,
                                   "lexical_constant", resolved.last, arity, nil, precharged_receiver: !built_receiver.nil?)
      end
      if unknown
        emit_call(node, namespace, scope, statement, method, built_receiver || receiver_segments,
                  "lexical_constant", resolved.last, nil, "dynamic_bulk_arguments", precharged_receiver: !built_receiver.nil?)
      end
    end

    def extract_client_call(node, namespace, scope, statement, method)
      if node.call_operator_loc&.slice == "&."
        emit_call(node, namespace, scope, statement, method, nil, nil, nil, nil, "safe_navigation_receiver")
        return
      end
      arguments = node.arguments&.arguments || []
      payload = arguments.one? ? unwrap_parentheses(arguments.first) : nil
      unless payload.is_a?(Prism::HashNode) || payload.is_a?(Prism::KeywordHashNode)
        emit_call(node, namespace, scope, statement, method, nil, nil, nil, nil, "dynamic_client_payload")
        return
      end
      associations = payload.elements.select { |element| element.is_a?(Prism::AssocNode) }
      class_node, class_status = client_hash_value(payload.elements, "class")
      args_node, args_status = client_hash_value(payload.elements, "args")
      args_node = unwrap_parentheses(args_node)
      invalid_keys = associations.any? do |association|
        key = unwrap_parentheses(association.key)
        next false if key.is_a?(Prism::StringNode)
        next false unless key.static_literal?
        method != "push_bulk" || !key.is_a?(Prism::SymbolNode) || !%w[at batch_size spread_interval].include?(unescape_literal(key))
      end
      reason = "unsupported_client_payload" if [class_status, args_status].any? { |status| %i[missing unsupported].include?(status) } || invalid_keys
      reason ||= "dynamic_client_class" if class_status == :unknown
      receiver_source, mode, rooted, precharged, class_reason = client_worker(class_node)
      reason ||= class_reason
      reason ||= method == "push" ? "dynamic_client_args" : "dynamic_bulk_arguments" if args_status == :unknown
      if reason
        emit_call(node, namespace, scope, statement, method, receiver_source, mode, rooted, nil, reason, precharged_receiver: precharged)
        return
      end
      if method == "push"
        unless args_node.is_a?(Prism::ArrayNode) && args_node.elements.none? { |element| element.is_a?(Prism::SplatNode) }
          emit_call(node, namespace, scope, statement, method, receiver_source, mode, rooted, nil, "dynamic_client_args", precharged_receiver: precharged)
          return
        end
        emit_call(node, namespace, scope, statement, method, receiver_source, mode, rooted, args_node.elements.length, nil, precharged_receiver: precharged)
      else
        arities, unknown = extract_bulk_arities(args_node)
        built_receiver = nil
        arities.each do |arity|
          built_receiver = emit_call(node, namespace, scope, statement, method, built_receiver || receiver_source, mode, rooted, arity, nil,
                                     precharged_receiver: precharged || !built_receiver.nil?)
        end
        if unknown
          emit_call(node, namespace, scope, statement, method, built_receiver || receiver_source, mode, rooted, nil, "dynamic_bulk_arguments",
                    precharged_receiver: precharged || !built_receiver.nil?)
        end
      end
    end

    def extract_bulk_arities(node)
      node = unwrap_parentheses(node)
      return [[], true] unless node.is_a?(Prism::ArrayNode)
      arities = []
      unknown = false
      node.elements.each do |element|
        element = unwrap_parentheses(element)
        if element.is_a?(Prism::ArrayNode) && element.elements.none? { |item| item.is_a?(Prism::SplatNode) }
          arities << element.elements.length
        else
          unknown = true
        end
      end
      [arities.uniq.sort, unknown]
    end

    def sidekiq_client?(node)
      resolved = constant(node)
      resolved && resolved.first == %w[Sidekiq Client]
    end

    def client_hash_value(elements, key)
      elements.reverse_each do |element|
        return [nil, :unknown] if element.is_a?(Prism::AssocSplatNode)
        entry_key = unwrap_parentheses(element.key)
        if entry_key.is_a?(Prism::StringNode)
          return [element.value, :known] if unescape_literal(entry_key) == key
        elsif !entry_key.static_literal?
          return [nil, :unsupported]
        end
      end
      [nil, :missing]
    end

    def client_worker(node)
      node = unwrap_parentheses(node)
      resolved = constant(node)
      return [resolved.first, "client_constant", resolved.last, false, nil] if resolved
      if node.is_a?(Prism::StringNode)
        raw = unescape_literal(node)
        name = CanonicalWorkerName.parse(raw, budget: @budget)
        return [name, "exact_string", false, true, nil] if name
        return [nil, nil, nil, false, "unsupported_client_payload"]
      end
      [nil, nil, nil, false, "dynamic_client_class"]
    end

    def unescape_literal(node)
      charge_lex(node.location.length)
      bound = utf8_bound(node.location.length)
      @budget.reserve(bound)
      value = node.unescaped
      @budget.reserve(value.bytesize - bound) if value.bytesize > bound
      value
    end

    def emit_call(node, namespace, scope, statement, method, receiver_source, resolution_mode, root, arity, reason, precharged_receiver: false)
      # The call record, its receiver text and its fingerprint list are
      # reserved before any of them exists.
      receiver_bytes = if precharged_receiver || receiver_source.nil?
                         0
                       elsif receiver_source.is_a?(Array)
                         segments_bytes(receiver_source)
                       else
                         receiver_source.bytesize
                       end
      retain(14)
      @budget.reserve(receiver_bytes)
      receiver = receiver_source.is_a?(Array) ? join_utf8_segments(receiver_source) : receiver_source
      location = loc(node, reason ? "unknown_call" : "producer")
      @calls << Call.new(@revision, @path, location, receiver, resolution_mode, root,
                         namespace, scope, method, arity, reason,
                         [@path, scope, normalize(node.location), normalize((statement || node).location)])
      receiver
    end

    def loc(node, role)
      range = node.location
      length = range.length
      if length.positive?
        finish = range.end_offset
        newline = @source_bytes.index("\n", range.start_offset)
        finish = newline if newline && newline < finish
        length = finish - range.start_offset
      end
      bound = utf8_bound(length)
      @budget.reserve(48 + bound)
      excerpt = nil
      if length.positive?
        excerpt = @source.byteslice(range.start_offset, length).force_encoding(@source_encoding).strip.encode(Encoding::UTF_8)
        @budget.reserve(excerpt.bytesize - bound) if excerpt.bytesize > bound
      end
      Location.new(@revision, @path, range.start_line, range.start_column + 1, role, excerpt)
    end

    def diagnostic_location(line, column)
      {revision: @revision, path: @path, line: line, column: column}
    end
  end

  class SnapshotBuilder
    def initialize(repository, config, budget: Budget.new)
      @repository, @config, @budget = repository, config, budget
    end

    def build(label, ref, sha)
      @budget.open_revision(label)
      entries = @repository.entries(sha)
      selected = entries.select { |entry| @config.scan?(entry.path) }
      tracked = entries.select { |entry| entry.path.end_with?(".rb") }
      index = DefinedConstantIndex.new(budget: @budget)
      fragments, calls, unknowns, errors, bindings, alias_candidates, ambiguous_bindings = [], [], [], [], [], [], []
      @budget.admit(:selected_bytes, selected.sum(&:size))
      @repository.each_blob(selected) do |entry, bytes|
        path = entry.path
        begin
          result = Analyzer.new(label, path, bytes, index: index, budget: @budget).analyze
          @budget.retain(result.fragments.length + result.calls.length + result.unknowns.length +
                         result.bindings.length * 2 + result.alias_candidates.length + result.ambiguous_bindings.length)
          fragments.concat(result.fragments)
          calls.concat(result.calls)
          unknowns.concat(result.unknowns)
          bindings.concat(result.bindings)
          alias_candidates.concat(result.alias_candidates)
          ambiguous_bindings.concat(result.ambiguous_bindings)
        rescue Error => error
          raise unless error.category == "parse_error"
          errors << error
        end
      end
      unless errors.empty?
        diagnostics = errors.flat_map do |error|
          error.diagnostics || [{category: error.category, message: error.message, location: error.location}]
        end.sort_by { |item| [item[:location]&.fetch(:revision, ""), item[:location]&.fetch(:path, ""), item[:location]&.fetch(:line, 0), item[:location]&.fetch(:column, 0), item[:message]] }
        raise Error.syntax(diagnostics, errors)
      end
      workers = {}
      @budget.charge(:work, fragments.length + 1)
      @budget.retain(2 * fragments.length)
      groups = fragments.group_by(&:name)
      # The name list exists only to be ordered.
      @budget.retain(groups.length)
      names = groups.keys
      sort_in_place(names) { |left, right| left <=> right }
      names.each do |name|
        group = groups.fetch(name)
        next unless group.any? { |fragment| !fragment.includes.empty? }
        relevant_count = group.count { |fragment| !fragment.includes.empty? || !fragment.performs.empty? }
        include_count = group.sum { |fragment| fragment.includes.length }
        include_token_count = group.sum { |fragment| fragment.include_tokens.length }
        perform_count = group.sum { |fragment| fragment.performs.length }
        # Every derived list, joined signature string, and the derived Contract
        # fact itself are reserved before allocation; FingerprintOrder admits
        # its own sort keys, and sort_in_place every comparison.
        @budget.fact
        @budget.charge(:work, relevant_count + include_count + include_token_count + perform_count * 2 + 1)
        @budget.retain(20 + 6 * relevant_count + 2 * include_count + include_token_count + 5 * perform_count, name)
        relevant = group.select { |fragment| !fragment.includes.empty? || !fragment.performs.empty? }
        includes = group.flat_map(&:includes)
        performs = group.flat_map(&:performs)
        declarations = relevant.map(&:declaration)
        sort_in_place(declarations) { |left, right| compare_locations(left, right) }
        sort_in_place(performs) { |left, right| compare_locations(left.location, right.location) }
        locations = (declarations + includes + performs.map(&:location)).uniq
        sort_in_place(locations) { |left, right| compare_locations(left, right) }
        scope_parts = relevant.map { |fragment| [fragment.declaration.path, fragment.lexical_scope] }
        include_part_list = relevant.flat_map(&:include_tokens)
        perform_part_list = performs.map(&:tokens)
        fingerprint_parts = [scope_parts, include_part_list, perform_part_list].map { |list| FingerprintOrder.call(list, @budget) }
        if performs.length != 1
          reason = performs.empty? ? "missing_perform" : "multiple_perform_definitions"
          signatures_bytes = performs.empty? ? 0 : performs.sum { |perform| perform.signature.bytesize } + 3 * (performs.length - 1)
          @budget.reserve(signatures_bytes)
          # The signature list exists only to be ordered and joined.
          @budget.retain(performs.length)
          signature_list = performs.map(&:signature)
          sort_in_place(signature_list) { |left, right| left <=> right }
          signatures = signature_list.join(" | ")
          workers[name] = Contract.new(name, nil, nil, nil, signatures.empty? ? nil : signatures, reason, locations, declarations, fingerprint_parts)
          next
        end
        perform = performs.first
        if perform.reason
          workers[name] = Contract.new(name, nil, nil, nil, perform.signature, perform.reason, locations, declarations, fingerprint_parts)
        else
          workers[name] = Contract.new(name, perform.required, perform.rest ? nil : perform.required + perform.optional, perform.forwarding ? "forwarding" : "positional", perform.signature, nil, locations, declarations, fingerprint_parts)
        end
      end
      aliases = AliasResolver.new(workers, bindings, alias_candidates, ambiguous_bindings, budget: @budget).resolve
      RevisionSnapshot.new(label: label, ref: ref, sha: sha, workers: workers, aliases: aliases, calls: calls, unknowns: unknowns, index: index,
                           files_scanned: selected.length, tracked_ruby: tracked, bindings: bindings)
    end

    private

    # Orders a list `build` owns, without building sort keys. Each comparison
    # is admitted as one unit of common work before it runs.
    def sort_in_place(list)
      list.sort! do |left, right|
        @budget.charge(:work)
        yield left, right
      end
    end

    # One comparison, whichever field decides it.
    def compare_locations(left, right)
      (left.path <=> right.path).nonzero? || (left.line <=> right.line).nonzero? ||
        (left.column <=> right.column).nonzero? || left.role <=> right.role
    end
  end
end
