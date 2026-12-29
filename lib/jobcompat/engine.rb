require_relative "limits"

module Jobcompat
  class Engine
    DIRECTIONS = %w[base_to_head head_to_base head_to_head].freeze
    REVISIONS = %w[base head].freeze
    TITLES = {
      "JC001" => "Old payload rejected by new worker", "JC002" => "New payload rejected by old worker",
      "JC003" => "Current producer/consumer mismatch", "JC004" => "Worker identity absent from HEAD source",
      "JC005" => "New worker enqueued before old fleet can understand it", "JC006" => "Worker contract narrowed without sufficient producer evidence",
      "JC007" => "Compatibility could not be proven"
    }.freeze
    # Most visits to each element of an unknown root's fingerprint: one to
    # measure it, then three in each of the two groupings of `unknown_findings`
    # (`group_by` hashes a new key to look it up and again to store it, and
    # Ruby hashes the first eight keys once more when a small Hash grows).
    STRUCTURAL_VISITS = 7

    attr_reader :base, :head, :calls

    def initialize(base, head, budget: Budget.new)
      @base, @head, @budget = base, head, budget
      @consumers = {"base" => {}, "head" => {}}
      # The lookup indexes built below are admitted, with the work of scanning
      # them, before any of them exists.
      count = base.workers.length + head.workers.length + base.aliases.length + head.aliases.length + base.calls.length + head.calls.length
      @budget.charge(:work, count * 8)
      @budget.retain_pair(64 * count + 64)
      @lookup_names = (base.workers.keys + head.workers.keys + base.aliases.keys + head.aliases.keys).uniq
      @lookup_set = @lookup_names.to_h { |name| [name, true] }
      @calls = {"base" => resolve(base), "head" => resolve(head)}
      referenced = calls.values.flatten.flat_map { |call| [call[:worker], call[:attributed_worker]] }.compact
      shared_aliases = (base.aliases.keys & head.aliases.keys).select { |name| base.aliases[name].static_reference || head.aliases[name].static_reference }
      @names = (base.workers.keys + head.workers.keys +
                base.aliases.values.select(&:resolved?).map(&:name) +
                shared_aliases + referenced).uniq
      @names.sort! do |left, right|
        @budget.charge(:work)
        left <=> right
      end
      @calls_by_worker = {"base" => calls["base"].group_by { |call| call[:worker] },
                          "head" => calls["head"].group_by { |call| call[:worker] }}
      @presence_requests = {
        "head" => @names.select { |name| consumer("base", name) && !consumer("head", name) },
        "base" => @names.select { |name| consumer("head", name) && !consumer("base", name) && @calls_by_worker["head"].key?(name) }
      }
      @presence_request_sets = @presence_requests.transform_values { |names| names.to_h { |name| [name, true] } }
      @names_set = @names.to_h { |name| [name, true] }
      @identity_calls = @calls.transform_values { |items| items.select { |call| call[:identity_reason] }.group_by { |call| call[:attributed_worker] } }
    end

    def presence_requests
      @presence_requests
    end

    def evaluate(with_explanations: false)
      findings = []
      explanations = {}.compare_by_identity
      workers = @names.map do |name|
        @budget.charge(:work, 2)
        b = consumer("base", name)
        h = consumer("head", name)
        bc = @calls_by_worker["base"].fetch(name, [])
        hc = @calls_by_worker["head"].fetch(name, [])
        @budget.charge(:work, (bc.length + hc.length) * 3)
        base_presence = presence(base, name, b, @presence_request_sets["base"].key?(name))
        head_presence = presence(head, name, h, @presence_request_sets["head"].key?(name))
        if b && !h
          if head_presence == "absent"
            item = finding("JC004", name, ["base", "head"], ["base_to_head"], nil, nil,
                           "The serialized worker identity is absent from HEAD tracked Ruby source.",
                           "Queued, retried, or scheduled jobs may still reference this class name.",
                           ["Keep the worker class or a supported compatibility alias until retained jobs can no longer run."],
                           proof(b.declaration_locations, contract_proof(b), producer_proof(hc)))
            findings << item
            aliases = alias_provenance(name) if with_explanations
            explanations[item] = ExplanationBuilder.jc004(worker: name, base_contract: b, head_producers: hc,
                                                          aliases: aliases, budget: @budget) if with_explanations
          elsif !head.aliases.key?(name)
            item = presence_unknown(name, head_presence, proof(b.declaration_locations, head.index.locations(name)), "base_to_head", "head")
            findings << item
            explanations[item] = ExplanationBuilder.presence_unknown(worker: name, status: head_presence, revision: "head", budget: @budget) if with_explanations
          end
        elsif h && !b && !hc.empty?
          if base_presence == "absent"
            item = finding("JC005", name, ["base", "head"], ["head_to_base"], nil, nil,
                           "HEAD can enqueue a serialized worker identity absent from base tracked Ruby source.",
                           "If an old Sidekiq process can consume this job during the rolling deployment, it cannot resolve the new worker class.",
                           ["Deploy the worker class or compatibility alias before activating its producer."], proof(h.declaration_locations, producer_proof(hc)))
            findings << item
            aliases = alias_provenance(name) if with_explanations
            explanations[item] = ExplanationBuilder.jc005(worker: name, head_contract: h, head_calls: hc,
                                                          aliases: aliases, budget: @budget) if with_explanations
          elsif !base.aliases.key?(name)
            item = presence_unknown(name, base_presence, proof(h.declaration_locations, base.index.locations(name)), "head_to_base", "base")
            findings << item
            explanations[item] = ExplanationBuilder.presence_unknown(worker: name, status: base_presence, revision: "base", budget: @budget) if with_explanations
          end
        end

        @budget.charge(:work, (bc.length + hc.length) * 2)
        @budget.retain_pair(4 * (bc.length + hc.length) + 32)
        base_groups = bc.select { |call| !call[:reason] && !call[:arity].nil? }.group_by { |call| call[:arity] }
        head_groups = hc.select { |call| !call[:reason] && !call[:arity].nil? }.group_by { |call| call[:arity] }
        proven_narrow = false
        if b&.known? && h&.known?
          sorted_arity_groups(base_groups).each do |arity, group|
            next unless b.accepts?(arity) && !h.accepts?(arity)
            head_same = head_groups.fetch(arity, []).select { |call| !h.accepts?(call[:arity]) }
            directions = ["base_to_head"]
            directions << "head_to_head" unless head_same.empty?
            locations = proof(producer_proof(group), contract_proof(b), contract_proof(h), producer_proof(head_same))
            item = finding("JC001", name, head_same.empty? ? ["base", "head"] : ["base", "head"], directions, arity, nil,
                           "Base emits #{arity} #{argument_word(arity)}, but the HEAD worker accepts #{h.display_range}.",
                           "Jobs queued by the base revision may fail after deployment.",
                           ["Make the HEAD worker accept old payloads.", "Narrow only after queue, retry, and schedule retention is handled."], locations)
            findings << item
            aliases = alias_provenance(name) if with_explanations
            explanations[item] = ExplanationBuilder.jc001(arity: arity, base_contract: b, head_contract: h, head_witness: !head_same.empty?,
                                                          aliases: aliases, budget: @budget) if with_explanations
            proven_narrow = true
          end
        end
        current_removed_witness = false
        if h&.known?
          sorted_arity_groups(head_groups).each do |arity, group|
            if !h.accepts?(arity)
              next if findings.any? do |item|
                @budget.charge(:work)
                item[:rule_id] == "JC001" && item[:worker] == name && item[:payload_arity] == arity
              end
              item = finding("JC003", name, ["head"], ["head_to_head"], arity, nil,
                             "HEAD emits #{arity} #{argument_word(arity)}, but its worker accepts #{h.display_range}.",
                             "Current HEAD jobs can fail when executed.", ["Align the enqueue payload with the HEAD perform signature."],
                             proof(producer_proof(group), contract_proof(h)))
              findings << item
              aliases = alias_provenance(name, head) if with_explanations
              explanations[item] = ExplanationBuilder.jc003(arity: arity, head_contract: h,
                                                            aliases: aliases, budget: @budget) if with_explanations
              current_removed_witness ||= b&.known? && b.accepts?(arity)
            elsif b&.known? && !b.accepts?(arity)
              item = finding("JC002", name, ["base", "head"], ["head_to_base"], arity, nil,
                             "HEAD emits #{arity} #{argument_word(arity)}, but the base worker accepts #{b.display_range}.",
                             "A new producer can enqueue work that an old worker cannot execute during a rolling deploy.",
                             ["Deploy the optional worker argument first.", "Start enqueueing the new argument in a later release."],
                             proof(producer_proof(group), contract_proof(b), contract_proof(h)))
              findings << item
              aliases = alias_provenance(name) if with_explanations
              explanations[item] = ExplanationBuilder.jc002(arity: arity, base_contract: b, head_contract: h,
                                                            aliases: aliases, budget: @budget) if with_explanations
            end
          end
        end
        if b&.known? && h&.known?
          unless h.superset_of?(b) || proven_narrow || current_removed_witness
            removed = removed_arity_ranges(b, h)
            label = removed.length == 1 && removed.first.match?(/\A\d+\z/) ? "arity" : "arities"
            item = finding("JC006", name, ["base", "head"], ["base_to_head"], nil, nil,
                           "The HEAD worker removed #{label} #{removed.join(', ')} from the base contract; no qualifying producer witness was found.",
                           "No repository producer callsite found does not prove that no queued, scheduled, retried, historical, or externally enqueued payload exists.",
                           ["Keep the broader signature through the retention window, or document a proven drain."],
                           proof(contract_proof(b), contract_proof(h)))
            findings << item
            aliases = alias_provenance(name) if with_explanations
            explanations[item] = ExplanationBuilder.jc006(worker: name, base_contract: b, head_contract: h, removed: removed,
                                                          aliases: aliases, budget: @budget) if with_explanations
          end
        end

        @budget.retain_pair(48 + alias_slots(base, name) + alias_slots(head, name) + 8 * (bc.length + hc.length))
        {
          name: name, base_presence: base_presence, head_presence: head_presence,
          base_alias: base.aliases[name]&.as_json, head_alias: head.aliases[name]&.as_json,
          base_contract: b&.as_json, head_contract: h&.as_json,
          producer_arities: {base: sorted_arities(bc),
                             head: sorted_arities(hc),
                             base_unknown_calls: bc.count { |call| call[:reason] }, head_unknown_calls: hc.count { |call| call[:reason] }},
          compatibility: {base_to_base: cell(bc, b, base_presence), base_to_head: cell(bc, h, head_presence),
                          head_to_base: cell(hc, b, base_presence), head_to_head: cell(hc, h, head_presence)}
        }
      end
      findings.concat(unknown_findings(explanations: with_explanations ? explanations : nil))
      @budget.charge(:work, findings.length * 20)
      findings = findings.sort do |left, right|
        @budget.charge(:work)
        finding_sort_key(left) <=> finding_sort_key(right)
      end
      result = {findings: findings, workers: workers}
      result[:explanations] = explanations if with_explanations
      result
    end

    private

    def consumer(label, name)
      cache = @consumers.fetch(label)
      return cache[name] if cache.key?(name)
      snapshot = label == "base" ? base : head
      # The cache slot and the derived contract are admitted before they exist.
      @budget.retain_pair(2)
      cache[name] = snapshot.consumer(name, budget: @budget)
    end

    def alias_slots(snapshot, name)
      binding = snapshot.aliases[name]
      binding ? binding.chain.length * 2 + 8 : 0
    end

    def resolve(snapshot)
      @budget.charge(:work, snapshot.calls.length * 24)
      @budget.retain_pair(8 * snapshot.calls.length)
      ordered_calls = snapshot.calls.sort do |left, right|
        @budget.charge(:work)
        call_sort_key(left) <=> call_sort_key(right)
      end
      ordered_calls.filter_map do |call|
        @budget.charge(:work, 4)
        worker = nil
        attributed_worker = nil
        binding = nil
        binding_locations = []
        identity_reason = nil
        if call.receiver
          candidates = if call.resolution_mode == "exact_string" || call.root
                         [call.receiver]
                       else
                         namespace_candidates(call)
                       end
          worker = producer_identity(snapshot, candidates, call.resolution_mode)
          attributed_worker = worker
          if worker && call.resolution_mode != "exact_string" && snapshot.aliases.key?(worker)
            binding = snapshot.aliases[worker]
            worker = binding.resolved? ? binding.target : nil if binding
            binding_locations = snapshot.workers.fetch(binding.target).locations if binding.resolved?
          elsif worker && alias_lookup?(candidates, call.resolution_mode) && snapshot.bindings.key?(worker) && !snapshot.workers.key?(worker)
            worker_bindings = snapshot.bindings.fetch(worker)
            @budget.charge(:work, worker_bindings.length)
            @budget.retain_pair(worker_bindings.length)
            binding_locations = worker_bindings.map(&:location)
            identity_reason = "worker_not_recognized"
            worker = nil
          elsif worker && call.resolution_mode != "exact_string" && !snapshot.workers.key?(worker) && (base.aliases.key?(worker) || head.aliases.key?(worker))
            worker = nil
          end
          client_target = %w[client_constant exact_string].include?(call.resolution_mode)
          next unless worker || attributed_worker || client_target || (!call.root && call.namespace.nil?)
        end
        identity_reason ||= binding && !binding.resolved? ? binding.unknown_reason : nil
        identity_reason ||= "alias_target_unresolved" if worker.nil? && attributed_worker
        reason = identity_reason || call.unknown_reason
        reason ||= "dynamic_client_class" if call.receiver && worker.nil? && %w[client_constant exact_string].include?(call.resolution_mode)
        reason ||= call.namespace.nil? ? "unsupported_constant_path" : "dynamic_receiver" if worker.nil?
        extra_locations = (binding&.locations&.length || 0) + binding_locations.length
        @budget.fact_pair
        @budget.charge(:work, extra_locations) if extra_locations.positive?
        @budget.retain_pair(12 + extra_locations)
        call_locations = [call.location]
        call_locations.concat(binding.locations) if binding
        call_locations.concat(binding_locations) unless binding_locations.empty?
        build_producer_record(worker, attributed_worker, identity_reason, call, call_locations, reason)
      end
    end

    def build_producer_record(worker, attributed_worker, identity_reason, call, call_locations, reason)
      {worker: worker, attributed_worker: attributed_worker, identity_known: !worker.nil?, identity_reason: identity_reason,
       location: call.location, locations: call_locations,
       arity: call.arity, reason: reason, raw: call}
    end

    def call_sort_key(call)
      [call.path, call.location.line, call.location.column, call.method,
       call.arity.nil? ? Float::INFINITY : call.arity, call.unknown_reason.to_s]
    end

    # Candidates expanded from the lexical namespace are admitted, with the
    # work of scanning them, before any is built.
    def namespace_candidates(call)
      namespace = call.namespace.to_a
      @budget.charge(:work, namespace.length + 1)
      @budget.reserve_pair(8 * (namespace.length + 1) + namespace.sum { |prefix| prefix.bytesize + call.receiver.bytesize + 2 } + call.receiver.bytesize)
      ConstantLookup.candidates(call.receiver, false, call.namespace)
    end

    def producer_identity(snapshot, candidates, mode)
      # Every candidate the scans below may compare is charged first.
      @budget.charge(:work, candidates.length)
      if alias_lookup?(candidates, mode)
        local = candidates.find { |name| snapshot.bindings.key?(name) || snapshot.workers.key?(name) || snapshot.aliases.key?(name) }
        return local if local
      end
      candidates.find { |name| @lookup_set.key?(name) }
    end

    def alias_lookup?(candidates, mode)
      @budget.charge(:work, candidates.length)
      mode != "exact_string" && candidates.any? { |name| base.aliases.key?(name) || head.aliases.key?(name) }
    end

    def presence(snapshot, name, contract, queried)
      return snapshot.presence(name) if contract || snapshot.aliases.key?(name)
      return "not_checked" unless queried
      snapshot.index.status(name)
    end

    def producer_proof(group)
      @budget.charge(:work, group.length)
      count = group.sum { |call| call[:locations].length }
      @budget.charge(:work, count)
      @budget.retain_pair(count)
      group.flat_map { |call| call[:locations] }
    end

    # Concatenates proof location lists. Both the scan work and the joined list
    # are admitted before any of the copies are made.
    def proof(*lists)
      @budget.charge(:work, lists.length)
      count = lists.sum(&:length)
      @budget.charge(:work, count)
      @budget.retain_pair(count)
      combined = []
      lists.each { |list| combined.concat(list) }
      combined
    end

    def alias_provenance(name, *snapshots)
      snapshots = [base, head] if snapshots.empty?
      snapshots.filter_map do |snapshot|
        binding = snapshot.aliases[name]
        next unless binding
        label = snapshot.label.upcase
        # Logical slots (1 array slot) and UTF-8 string bytes are charged in
        # their own units before the formatted provenance line is allocated.
        if binding.resolved?
          @budget.charge(:work, binding.chain.length)
          chain_bytes = binding.chain.sum(&:bytesize) + 4 * [binding.chain.length - 1, 0].max
          @budget.retain_pair(1)
          @budget.reserve_pair(22 + label.bytesize + chain_bytes)
          line = +"Alias (#{label}): "
          binding.chain.each_with_index do |item, index|
            line << " -> " if index.positive?
            line << item
          end
          line << " (resolved)."
          line
        elsif binding.chain.length > 1
          @budget.charge(:work, binding.chain.length)
          chain_bytes = binding.chain.sum(&:bytesize) + 4 * (binding.chain.length - 1)
          @budget.retain_pair(1)
          @budget.reserve_pair(14 + label.bytesize + chain_bytes + binding.unknown_reason.bytesize)
          line = +"Alias (#{label}): "
          binding.chain.each_with_index do |item, index|
            line << " -> " if index.positive?
            line << item
          end
          line << " (#{binding.unknown_reason})."
          line
        else
          @budget.retain_pair(1)
          @budget.reserve_pair(24 + label.bytesize + binding.unknown_reason.bytesize)
          "Alias (#{label}): unresolved (#{binding.unknown_reason})."
        end
      end
    end

    def contract_proof(contract)
      return contract.locations if base.aliases.key?(contract.name) || head.aliases.key?(contract.name)
      @budget.charge(:work, contract.locations.length)
      @budget.retain_pair(contract.locations.length)
      contract.locations.select { |location| location.role == "consumer" }
    end

    def cell(producers, consumer, status)
      return "not_applicable" if producers.empty?
      @budget.charge(:work, producers.length)
      @budget.retain_pair(producers.length)
      known = producers.filter_map { |call| call[:arity] unless call[:reason] }
      return "fail" if consumer&.known? && known.any? { |arity| !consumer.accepts?(arity) }
      return "unknown" if !consumer&.known? && status != "absent"
      return "unknown" if producers.any? { |call| call[:reason] }
      return "not_applicable" if status == "absent"
      "pass"
    end

    def argument_word(number) = number == 1 ? "argument" : "arguments"

    def removed_arity_ranges(base_contract, head_contract)
      ranges = []
      if head_contract.min_arity > base_contract.min_arity
        last = [head_contract.min_arity - 1, base_contract.max_arity].compact.min
        ranges << [base_contract.min_arity, last]
      end
      if head_contract.max_arity && (base_contract.max_arity.nil? || head_contract.max_arity < base_contract.max_arity)
        first = [base_contract.min_arity, head_contract.max_arity + 1].max
        ranges << [first, base_contract.max_arity]
      end
      ranges.map do |first, last|
        last.nil? ? "#{first}..∞" : (first == last ? first.to_s : "#{first}..#{last}")
      end
    end

    def sorted_arity_groups(groups)
      return [] if groups.empty?

      @budget.charge(:work, groups.length)
      @budget.retain_pair(3 * groups.length)
      entries = groups.to_a
      entries.sort! do |left, right|
        @budget.charge(:work)
        left.first <=> right.first
      end
    end

    def sorted_arities(calls)
      return [] if calls.empty?

      @budget.charge(:work, calls.length)
      arities = calls.filter_map { |call| call[:arity] unless call[:reason] }.uniq
      arities.sort! do |left, right|
        @budget.charge(:work)
        left <=> right
      end
    end

    def finding(rule, worker, revisions, directions, arity, reason, message, risk, remediation, locations)
      @budget.fact_pair
      @budget.charge(:work, locations.length + 1)
      @budget.retain_pair(16 + 4 * locations.length + remediation.length * 2, message, risk, *remediation)
      unique_locations = locations.compact.uniq
      sorted_locations = unique_locations.sort do |left, right|
        @budget.charge(:work)
        location_sort_key(left) <=> location_sort_key(right)
      end
      build_finding_record(rule, worker, revisions, directions, arity, reason, message, risk, remediation, sorted_locations)
    end

    def build_finding_record(rule, worker, revisions, directions, arity, reason, message, risk, remediation, sorted_locations)
      {rule_id: rule, title: TITLES.fetch(rule), severity: rule <= "JC005" ? "error" : "warning", worker: worker,
       revisions: revisions.sort_by { |revision| REVISIONS.index(revision) }, directions: directions.sort_by { |direction| DIRECTIONS.index(direction) },
       unknown_reason: reason, message: message, risk: risk, remediation: remediation, payload_arity: arity, locations: sorted_locations}
    end

    def location_sort_key(loc)
      [REVISIONS.index(loc.revision), loc.path, loc.line, loc.column, loc.role]
    end

    def presence_unknown(name, status, locations, direction, revision)
      reason = {"defined_unrecognized" => "worker_not_recognized", "outside_scan_scope" => "outside_analysis_scope", "unverified" => "presence_unverified"}.fetch(status)
      finding("JC007", name, [revision], [direction], nil, reason,
              "#{name} is present or cannot be proven absent, but its Sidekiq contract is not recognized.",
              "Compatibility for this class transition cannot be proven from selected source.",
              ["Restore a directly recognized worker declaration, or inspect the deployment manually."], locations)
    end

    def unknown_findings(explanations: nil)
      roots = []
      [base, head].each do |snapshot|
        @names.each do |name|
          @budget.charge(:work, 2)
          contract = consumer(snapshot.label, name)
          next if !contract || contract.known?
          # Root record and its fingerprint list are admitted before either exists.
          @budget.retain_pair(14 + contract.locations.length)
          parts = ["consumer_contract", contract.unknown_reason, name, contract.fingerprint_parts]
          roots << {revision: snapshot.label, kind: "consumer_contract", reason: contract.unknown_reason, worker: name,
                    locations: contract.locations, parts: parts, offset: contract.locations.first&.line || 0}
        end
        snapshot.aliases.each do |name, binding|
          next if binding.resolved? || !@names_set.key?(name)
          producers = @identity_calls.fetch(snapshot.label, {}).fetch(name, [])
          @budget.charge(:work, producers.length + 1)
          producer_location_count = producers.sum { |call| call[:locations].length }
          total_locations = binding.locations.length + producer_location_count
          @budget.charge(:work, total_locations)
          @budget.retain_pair(16 + total_locations)
          combined_locations = []
          combined_locations.concat(binding.locations)
          producers.each { |call| combined_locations.concat(call[:locations]) }
          roots << {revision: snapshot.label, kind: "consumer_alias", reason: binding.unknown_reason, worker: name,
                    locations: combined_locations,
                    parts: ["consumer_alias", binding.unknown_reason, name, binding.fingerprint_parts, binding.chain],
                    chain: binding.chain, offset: 0}
        end
        snapshot.unknowns.each do |item|
          @budget.charge(:work, 1)
          @budget.retain_pair(10 + item.locations.length)
          roots << {revision: snapshot.label, kind: item.kind, reason: item.reason, worker: item.worker,
                    locations: item.locations, parts: [item.kind, item.reason, item.worker, item.fingerprint_parts], offset: item.locations.first&.line || 0}
        end
        calls[snapshot.label].each do |call|
          @budget.charge(:work, 1)
          next unless call[:reason]
          next if call[:identity_reason] && snapshot.aliases.key?(call[:attributed_worker])
          raw = call[:raw]
          kind = call[:identity_reason] || %w[dynamic_receiver unsupported_constant_path safe_navigation_receiver].include?(call[:reason]) ? "producer_receiver" : "producer_arity"
          diagnostic_worker = call[:worker] || (call[:identity_reason] && call[:attributed_worker])
          @budget.retain_pair(12 + call[:locations].length)
          roots << {revision: snapshot.label, kind: kind, reason: call[:reason], worker: diagnostic_worker,
                    locations: call[:locations], parts: [kind, call[:reason], diagnostic_worker, raw.fingerprint_parts],
                    offset: [call[:location].line, call[:location].column]}
        end
      end
      @budget.charge(:work, roots.length * 4)
      roots.each { |root| charge_structural_work(root[:parts]) }
      # Two grouped copies of the roots and one fingerprint list per root are
      # admitted before they are built.
      @budget.retain_pair(14 * roots.length)
      groups = roots.group_by { |root| [root[:revision], root[:parts]] }
      groups.each_value do |group|
        @budget.charge(:work, group.length * 2)
        ordered = group.sort do |left, right|
          @budget.charge(:work)
          left[:offset] <=> right[:offset]
        end
        ordered.each_with_index { |root, index| root[:fingerprint] = [root[:parts], ordered.length, index + 1] }
      end
      roots.group_by { |root| root[:fingerprint] }.values.map do |group|
        @budget.charge(:work, group.length)
        evidence_count = group.sum { |root| root[:locations].length }
        @budget.charge(:work, evidence_count)
        # Every list the finding carries (directions, revisions, and flattened
        # evidence locations) is admitted in slots before it is assembled.
        @budget.retain_pair(4 * group.length + evidence_count)
        first = group.first
        directions = group.flat_map do |root|
          case [root[:kind], root[:revision]]
          when ["producer_arity", "base"], ["producer_receiver", "base"] then ["base_to_head"]
          when ["producer_arity", "head"], ["producer_receiver", "head"] then ["head_to_base", "head_to_head"]
          when ["consumer_contract", "base"], ["worker_identity", "base"] then ["head_to_base"]
          when ["consumer_alias", "base"] then ["head_to_base"]
          when ["consumer_alias", "head"]
            @calls_by_worker["head"].key?(root[:worker]) ? ["base_to_head", "head_to_head"] : ["base_to_head"]
          else ["base_to_head", "head_to_head"]
          end
        end.uniq
        if first[:kind] == "producer_arity" && first[:worker]
          head_only_new = consumer("head", first[:worker]) && !consumer("base", first[:worker])
          directions.delete("head_to_base") if head_only_new && group.any? { |root| root[:revision] == "head" } && base.index.status(first[:worker]) == "absent"
        end
        alias_reason = %w[alias_target_unresolved alias_cycle alias_binding_conflict unsupported_alias_assignment].include?(first[:reason])
        @budget.admit(:derived_pair, @budget.count(:derived_pair) + first[:worker].to_s.bytesize * 2 + first[:reason].to_s.bytesize + 256)
        message = alias_reason ? alias_message(first[:worker], first[:reason]) : "#{first[:reason]} prevents a complete positional compatibility check."
        risk = alias_reason ? "Compatibility for jobs serialized as #{first[:worker]} cannot be proven from selected source." : "The affected producer or consumer contract is unknown."
        remediation = alias_reason ? ["Use one explicit static alias if it matches runtime behavior, or inspect the deployment manually."] : ["Use supported explicit syntax or inspect this call manually."]
        evidence = group.flat_map { |root| root[:locations] }
        item = finding("JC007", first[:worker], group.map { |root| root[:revision] }.uniq, directions, nil, first[:reason],
                       message, risk, remediation, evidence)
        if explanations
          explanations[item] = ExplanationBuilder.unknown_group(roots: group, message: message, budget: @budget)
        end
        item
      end
    end

    def alias_message(name, reason)
      case reason
      when "alias_target_unresolved" then "#{name} is bound as a compatibility alias, but its target cannot be resolved to a supported Sidekiq worker."
      when "alias_cycle" then "Compatibility alias resolution for #{name} enters a constant-alias cycle."
      when "alias_binding_conflict" then "#{name} has multiple or conflicting constant bindings, so its runtime job class cannot be proven."
      when "unsupported_alias_assignment" then "#{name} is assigned through syntax or control flow that does not prove one unconditional static compatibility alias."
      end
    end

    # Children are admitted by count before any of them is read. Only nested
    # lists are stacked, each after its own slot is admitted.
    def charge_structural_work(value)
      @budget.charge(:work, STRUCTURAL_VISITS)
      return unless value.is_a?(Array) && !value.empty?

      @budget.retain_pair(1)
      stack = [value]
      until stack.empty?
        current = stack.pop
        @budget.charge(:work, STRUCTURAL_VISITS * current.length)
        current.each do |child|
          next unless child.is_a?(Array) && !child.empty?

          @budget.retain_pair(1)
          stack.push(child)
        end
      end
    end

    def finding_sort_key(item)
      loc = item[:locations].first
      [item[:severity] == "error" ? 0 : 1, item[:rule_id], item[:worker] || "\u{10ffff}", item[:payload_arity] || Float::INFINITY,
       loc&.path.to_s, loc&.line || 0, item[:directions], item[:revisions], item[:unknown_reason].to_s]
    end
  end
end
