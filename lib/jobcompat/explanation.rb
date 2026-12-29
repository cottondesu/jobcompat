module Jobcompat
  Explanation = Data.define(:evidence, :decision, :boundary)

  module ExplanationBuilder
    REVISION_LABELS = {"base" => "BASE", "head" => "HEAD"}.freeze

    module_function

    def jc001(arity:, base_contract:, head_contract:, head_witness:, aliases:, budget: nil)
      evidence = start_explanation(budget)
      arity_text = arity.to_s
      word = argument_word(arity)
      base_range = range(base_contract)
      head_range = range(head_contract)
      add_line(evidence, budget, "BASE producer emits ", arity_text, " positional ", word, ".")
      add_line(evidence, budget, "BASE consumer accepts ", arity_text, " positional ", word, " (", base_range, ").")
      add_line(evidence, budget, "HEAD consumer accepts ", head_range, " positional ", range_word(head_contract), ", rejecting ", arity_text, ".")
      add_line(evidence, budget, "HEAD producer also emits ", arity_text, " positional ", word, ", enqueuing the same payload shape.") if head_witness
      add_shared_lines(evidence, budget, aliases)
      decision = if head_witness
                   make_text(budget, "A payload accepted in BASE (", arity_text, " positional ", word, ") is rejected by the HEAD worker (", head_range, "). HEAD producers still enqueue the same arity.")
                 else
                   make_text(budget, "A payload accepted in BASE (", arity_text, " positional ", word, ") is rejected by the HEAD worker (", head_range, ").")
                 end
      boundary = make_text(budget, "Static arity evidence; actual retained queue contents are not inspected.")
      build(evidence, decision, boundary)
    end

    def jc002(arity:, base_contract:, head_contract:, aliases:, budget: nil)
      evidence = start_explanation(budget)
      arity_text = arity.to_s
      word = argument_word(arity)
      add_line(evidence, budget, "HEAD producer emits ", arity_text, " positional ", word, ".")
      add_line(evidence, budget, "HEAD consumer accepts ", range(head_contract), " positional ", range_word(head_contract), ".")
      add_line(evidence, budget, "BASE consumer accepts ", range(base_contract), " positional ", range_word(base_contract), ", rejecting ", arity_text, ".")
      add_shared_lines(evidence, budget, aliases)
      decision = make_text(budget, "A payload enqueued by HEAD (", arity_text, " positional ", word, ") would be rejected by the base worker if an old process executes it during the rolling deployment.")
      boundary = make_text(budget, "Whether an old process consumes this queue, and when it retires, is not determined by static analysis.")
      build(evidence, decision, boundary)
    end

    def jc003(arity:, head_contract:, aliases:, budget: nil)
      evidence = start_explanation(budget)
      arity_text = arity.to_s
      add_line(evidence, budget, "HEAD producer emits ", arity_text, " positional ", argument_word(arity), ".")
      add_line(evidence, budget, "HEAD consumer accepts ", range(head_contract), " positional ", range_word(head_contract), ", rejecting ", arity_text, ".")
      add_shared_lines(evidence, budget, aliases)
      decision = make_text(budget, "HEAD's own producer and consumer disagree on payload arity.")
      boundary = make_text(budget, "Static arity evidence within HEAD; base-revision evidence does not affect this finding.")
      build(evidence, decision, boundary)
    end

    def jc004(worker:, base_contract:, head_producers:, aliases:, budget: nil)
      evidence = start_explanation(budget)
      add_consumer_fact(evidence, budget, "base", worker, base_contract)
      add_line(evidence, budget, "HEAD conservative presence check across tracked Ruby source proved ", worker, " absent.")
      if head_producers.any?
        sites = call_sites(distinct_call_sites(head_producers, budget: budget))
        add_line(evidence, budget, "HEAD still contains ", sites, " referencing this identity.")
      end
      add_shared_lines(evidence, budget, aliases)
      decision = make_text(budget, "A retained job serialized as ", worker, " cannot be resolved to a worker by HEAD tracked Ruby source.")
      boundary = make_text(budget, "Static absence does not prove the queue is empty; queued, retried, scheduled, historical, or externally enqueued jobs may still reference this identity.")
      build(evidence, decision, boundary)
    end

    def jc005(worker:, head_contract:, head_calls:, aliases:, budget: nil)
      evidence = start_explanation(budget)
      sites = call_sites(distinct_call_sites(head_calls, budget: budget))
      add_line(evidence, budget, "HEAD producer can enqueue the serialized worker identity ", worker, " (", sites, ").")
      attributed_set = {}
      head_calls.each do |call|
        budget&.charge(:work)
        attributed = call[:attributed_worker]
        next if attributed.nil? || attributed == worker || attributed_set.key?(attributed)

        budget&.retain_pair(3)
        attributed_set[attributed] = true
      end
      ordered_attributed = attributed_set.keys.sort do |left, right|
        budget&.charge(:work)
        left <=> right
      end
      ordered_attributed.each do |name|
        add_line(evidence, budget, "HEAD Class-object producer ", name, " serializes as the terminal identity ", worker, ".")
      end
      exact_string = head_calls.any? do |call|
        budget&.charge(:work)
        call[:raw].resolution_mode == "exact_string"
      end
      add_line(evidence, budget, "HEAD Client String producer keeps the exact identity ", worker, ".") if exact_string
      arity_set = {}
      head_calls.each do |call|
        budget&.charge(:work)
        next if call[:reason] || call[:arity].nil? || arity_set.key?(call[:arity])

        budget&.retain_pair(3)
        arity_set[call[:arity]] = true
      end
      unless arity_set.empty?
        ordered_arities = arity_set.keys.sort do |left, right|
          budget&.charge(:work)
          left <=> right
        end
        arity_texts = ordered_arities.map(&:to_s)
        joined_bytes = arity_texts.sum(&:bytesize) + 2 * (arity_texts.length - 1)
        prefix = "Known HEAD payload arities for this identity: "
        budget&.retain_pair(1)
        budget&.reserve_pair(prefix.bytesize + joined_bytes + 1)
        evidence << "#{prefix}#{arity_texts.join(', ')}."
      end
      add_consumer_fact(evidence, budget, "head", worker, head_contract)
      add_line(evidence, budget, "BASE conservative presence check across tracked Ruby source proved ", worker, " absent.")
      add_shared_lines(evidence, budget, aliases)
      decision = make_text(budget, "If an old Sidekiq process consumes this job's queue during the rolling deployment, it cannot resolve the serialized identity ", worker, ".")
      boundary = make_text(budget, "This does not prove unconditional failure; the risk is conditional on an old process consuming the relevant queue before retirement, which static analysis cannot determine.")
      build(evidence, decision, boundary)
    end

    def jc006(worker:, base_contract:, head_contract:, removed:, aliases:, budget: nil)
      evidence = start_explanation(budget)
      add_consumer_fact(evidence, budget, "base", worker, base_contract)
      add_consumer_fact(evidence, budget, "head", worker, head_contract)
      noun = removed.length == 1 && removed.first.match?(/\A\d+\z/) ? "arity" : "arities"
      removed_bytes = removed.sum(&:bytesize) + 2 * [removed.length - 1, 0].max
      prefix = "HEAD no longer accepts #{noun} "
      budget&.retain_pair(1)
      budget&.reserve_pair(prefix.bytesize + removed_bytes + 1)
      evidence << "#{prefix}#{removed.join(', ')}."
      add_line(evidence, budget, "No qualifying producer witness was found for the removed range in either revision.")
      add_shared_lines(evidence, budget, aliases)
      decision = make_text(budget, "The worker contract narrowed from ", range(base_contract), " to ", range(head_contract), " without a qualifying producer witness.")
      boundary = make_text(budget, "No repository producer witness does not prove that no queued, scheduled, retried, historical, or externally enqueued payload exists.")
      build(evidence, decision, boundary)
    end

    def presence_unknown(worker:, status:, revision:, budget: nil)
      evidence = start_explanation(budget)
      label = REVISION_LABELS.fetch(revision)
      case status
      when "defined_unrecognized"
        add_line(evidence, budget, worker, " is defined in ", label, " selected source, but is not recognized as a Sidekiq worker.")
      when "outside_scan_scope"
        add_line(evidence, budget, worker, " is declared only outside the scan scope in ", label, ".")
      when "unverified"
        add_line(evidence, budget, "Presence of ", worker, " in ", label, " could not be verified within the analysis budget.")
      end
      decision = make_text(budget, "The Sidekiq contract for ", worker, " is not recognized, so this transition cannot be proven.")
      boundary = make_text(budget, "Unknown is not a proof of compatibility; the affected evidence was excluded from the compatibility decision.")
      build(evidence, decision, boundary)
    end

    def unknown_group(roots:, message:, budget: nil)
      evidence = start_explanation(budget)
      roots.each { |root| add_root_fact(evidence, budget, root) }
      decision = make_text(budget, message)
      boundary = make_text(budget, "Unknown or unsupported evidence is not a proof of compatibility; the affected calls or contracts were excluded from the compatibility decision.")
      build(evidence, decision, boundary)
    end

    def root_fact(root, budget: nil)
      evidence = []
      add_root_fact(evidence, budget, root)
      evidence.first
    end

    def consumer_fact(revision, worker, contract, budget: nil)
      evidence = []
      add_consumer_fact(evidence, budget, revision, worker, contract)
      evidence.first
    end

    def add_root_fact(evidence, budget, root)
      budget&.charge(:work)
      label = REVISION_LABELS.fetch(root[:revision])
      case root[:kind]
      when "consumer_contract"
        add_line(evidence, budget, label, ": the consumer contract for ", root[:worker], " is unknown (", root[:reason], ").")
      when "consumer_alias"
        chain = root[:chain]
        if chain && chain.length > 1
          budget&.charge(:work, chain.length)
          path_bytes = chain.sum(&:bytesize) + 4 * (chain.length - 1)
          budget&.retain_pair(1)
          budget&.reserve_pair(14 + label.bytesize + path_bytes + root[:reason].bytesize)
          line = +"Alias (#{label}): "
          chain.each_with_index do |item, index|
            line << " -> " if index.positive?
            line << item
          end
          line << " (#{root[:reason]})."
          evidence << line
        else
          add_line(evidence, budget, "Alias (", label, "): unresolved (", root[:reason], ").")
        end
      when "worker_identity"
        add_line(evidence, budget, label, ": a Sidekiq-including class is declared through an unsupported constant path.")
      when "producer_receiver"
        if root[:worker]
          add_line(evidence, budget, label, ": the producer receiver for ", root[:worker], " could not be resolved (", root[:reason], ").")
        else
          add_line(evidence, budget, label, ": a producer receiver could not be resolved (", root[:reason], ").")
        end
      when "producer_arity"
        if root[:worker]
          add_line(evidence, budget, label, ": the payload arity for ", root[:worker], " could not be determined (", root[:reason], ").")
        else
          add_line(evidence, budget, label, ": a producer payload arity could not be determined (", root[:reason], ").")
        end
      end
    end

    def add_consumer_fact(evidence, budget, revision, worker, contract)
      label = REVISION_LABELS.fetch(revision)
      if contract.known?
        add_line(evidence, budget, label, " consumer ", worker, " accepts ", range(contract), " positional ", range_word(contract), ".")
      else
        add_line(evidence, budget, label, " consumer ", worker, " has an unknown contract (", contract.unknown_reason, ").")
      end
    end

    def start_explanation(budget)
      # 2 slots in Engine's explanations map + 3 slots on Explanation + 1 slot for evidence array.
      budget&.retain_pair(6)
      []
    end

    def add_line(evidence, budget, *parts)
      bytes = parts.sum { |part| part.to_s.bytesize }
      budget&.retain_pair(1)
      budget&.reserve_pair(bytes)
      evidence << parts.join
    end

    def add_shared_lines(evidence, budget, lines)
      return if lines.empty?

      budget&.retain_pair(lines.length)
      evidence.concat(lines)
    end

    def make_text(budget, *parts)
      bytes = parts.sum { |part| part.to_s.bytesize }
      budget&.reserve_pair(bytes)
      parts.join
    end

    def range_word(contract)
      contract.display_range.match?(/\A\d+\z/) ? argument_word(contract.display_range.to_i) : "arguments"
    end

    def range(contract)
      contract.display_range
    end

    def argument_word(number)
      number == 1 ? "argument" : "arguments"
    end

    def call_sites(number)
      "#{number} call site#{number == 1 ? '' : 's'}"
    end

    def distinct_call_sites(calls, budget: nil)
      seen = {}
      calls.each do |call|
        budget&.charge(:work)
        loc = call[:location]
        key = [loc.revision, loc.path, loc.line, loc.column]
        next if seen.key?(key)

        budget&.retain_pair(6)
        seen[key] = true
      end
      seen.length
    end

    def build(evidence, decision, boundary)
      Explanation.new(evidence.freeze, decision, boundary).freeze
    end
  end
end
