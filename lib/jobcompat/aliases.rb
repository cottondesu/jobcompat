require_relative "limits"

module Jobcompat
  ConstantBinding = Data.define(:name, :kind, :location, :fingerprint_parts)
  AliasCandidate = Data.define(:name, :reference, :root, :namespace, :supported, :location, :fingerprint_parts)
  AliasResolution = Data.define(:name, :status, :target, :chain, :unknown_reason, :locations, :fingerprint_parts, :static_reference) do
    def resolved? = status == "resolved"

    def as_json
      {status: status, target: target, chain: chain, unknown_reason: unknown_reason}
    end
  end

  module ConstantLookup
    def self.candidates(reference, root, namespace)
      return [reference] if root
      return [] if namespace.nil?

      (namespace.reverse.map { |prefix| "#{prefix}::#{reference}" } + [reference]).uniq
    end
  end

  class AliasResolver
    def initialize(workers, bindings, candidates, ambiguous_bindings = [], budget: Budget.new)
      @budget = budget
      seen_names = {}
      budget.charge(:work, candidates.length)
      candidates.each do |candidate|
        next if seen_names.key?(candidate.name)

        budget.charge(:alias_identities_revision)
        budget.charge(:alias_identities_pair)
        budget.retain(2)
        seen_names[candidate.name] = true
      end
      # The grouped indexes are copies by reference; their scan work and slots
      # are admitted before the groups are built.
      total_items = candidates.length + bindings.length + ambiguous_bindings.length
      budget.charge(:work, total_items)
      budget.retain(4 * total_items)
      @workers = workers
      grouped_bindings = bindings.group_by(&:name)
      budget.charge(:work, grouped_bindings.length)
      @bindings = grouped_bindings.transform_values { |group| sorted_bindings(group) }
      @candidates = candidates.group_by(&:name)
      @ambiguous_bindings = ambiguous_bindings.group_by(&:name)
    end

    def resolve
      @budget.charge(:alias_work, @candidates.length)
      @budget.retain(@candidates.length)
      names = @candidates.keys.sort { |left, right| @budget.charge(:alias_work); left <=> right }
      @budget.charge(:alias_work, names.length)
      names.to_h do |name|
        @budget.retain(2)
        [name, resolve_identity(name)]
      end.freeze
    end

    private

    def resolve_identity(name)
      chain = []
      locations = []
      parts = []
      visited = {}
      reason = nil
      current = name
      loop do
        @budget.charge(:alias_work)
        append(chain, current)
        if visited[current]
          reason = "alias_cycle"
          break
        end
        visited[current] = true
        candidates = @candidates.fetch(current, [])
        bindings = @bindings.fetch(current, [])
        conflicts = @ambiguous_bindings.fetch(leaf_name(current), [])
        unless conflicts.empty?
          @budget.charge(:alias_work, conflicts.length)
          @budget.retain(conflicts.length)
        end
        ambiguous = if conflicts.empty?
                      []
                    else
                      conflicts.reject do |item|
                        bindings.any? do |binding|
                          @budget.charge(:alias_work)
                          binding.location == item.location
                        end
                      end
                    end
        if candidates.empty? && @workers.key?(current) && ambiguous.empty?
          return resolution(name, current, chain, nil, locations, parts)
        end
        combined_count = bindings.length + ambiguous.length
        if ambiguous.empty?
          combined = bindings
        else
          @budget.charge(:alias_work, combined_count)
          @budget.retain(combined_count)
          combined = bindings + ambiguous
        end
        if combined_count.positive?
          @budget.charge(:alias_work, combined_count)
          @budget.retain(combined_count)
          combined.each { |item| locations << item.location }
        end
        @budget.retain(2 + combined_count)
        parts << [current, ordered_fingerprints(combined)]
        unless ambiguous.empty?
          reason = "alias_binding_conflict"
          break
        end
        if candidates.empty?
          reason = "alias_target_unresolved"
          break
        end
        if bindings.length != 1
          reason = "alias_binding_conflict"
          break
        end
        candidate = candidates.first
        unless candidate.supported
          reason = "unsupported_alias_assignment"
          break
        end
        candidates_for = lookup(candidate)
        target = candidates_for.find do |identity|
          @budget.charge(:alias_work)
          @bindings.key?(identity) || @workers.key?(identity)
        end
        unless target
          append(chain, candidates_for.first)
          reason = "alias_target_unresolved"
          break
        end
        current = target
      end
      resolution(name, nil, chain, reason, locations, parts)
    end

    def append(chain, identity)
      @budget.admit(:alias_chain_elements, chain.length + 1)
      @budget.charge(:alias_chain_total)
      @budget.retain(1)
      chain << identity
    end

    def lookup(candidate)
      namespace = candidate.namespace
      count = namespace ? namespace.length + 1 : 1
      @budget.charge(:alias_work, count)
      if !candidate.root && namespace
        bytes = namespace.sum { |prefix| prefix.bytesize + candidate.reference.bytesize + 2 } + candidate.reference.bytesize
        @budget.retain(count)
        @budget.reserve(bytes)
      else
        @budget.retain(1)
      end
      ConstantLookup.candidates(candidate.reference, candidate.root, namespace)
    end

    def sorted_bindings(group)
      group.sort do |left, right|
        @budget.charge(:alias_work)
        [left.location.path, left.location.line, left.location.column] <=> [right.location.path, right.location.line, right.location.column]
      end
    end

    def ordered_fingerprints(items)
      return [] if items.empty?

      # One fingerprint needs no sort key, so its structure is never walked.
      if items.length == 1
        @budget.charge(:alias_work)
        @budget.retain(1)
        return [items.first.fingerprint_parts]
      end
      # Each `[parts.inspect, parts]` pair, list slot, element work step, visit
      # to a nested element, and escaped `inspect` sort key string is admitted
      # before it happens.
      @budget.charge(:alias_work, items.length * 2)
      @budget.retain(4 * items.length)
      items.each { |item| @budget.reserve_inspect(item.fingerprint_parts, work: :alias_work) }
      pairs = items.map do |item|
        parts = item.fingerprint_parts
        [parts.inspect, parts]
      end
      pairs.sort! do |left, right|
        @budget.charge(:alias_work)
        left.first <=> right.first
      end
      pairs.map(&:last)
    end

    def resolution(name, target, chain, reason, locations, parts)
      # The record, deduplication scan work, and the copy `uniq` makes of the
      # collected locations; chain and fingerprint parts were admitted earlier.
      @budget.charge(:alias_work, locations.length + 1)
      @budget.retain(8 + locations.length)
      AliasResolution.new(name, reason ? "unknown" : "resolved", target, chain.freeze, reason,
                          locations.uniq.freeze, parts.freeze, static_reference?(name))
    end

    def static_reference?(name)
      @candidates.fetch(name).any? do |candidate|
        @budget.charge(:alias_work)
        candidate.reference
      end
    end

    def leaf_name(name)
      offset = name.b.rindex("::")
      offset ? name.byteslice(offset + 2, name.bytesize - offset - 2).force_encoding(name.encoding) : name
    end
  end
end
