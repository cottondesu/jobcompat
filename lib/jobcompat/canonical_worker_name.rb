require "prism"

module Jobcompat
  # Internal: the single authority for canonical String worker names, shared by
  # producer analysis (Client String "class" values) and Config (ignore[].worker).
  # Prism decides what a Ruby constant path is; no handwritten identifier grammar.
  module CanonicalWorkerName
    # Returns the canonical UTF-8 name when value is exactly one complete,
    # non-root-qualified static constant path, or nil otherwise. The input is
    # never trimmed or Unicode-normalized.
    def self.parse(value, budget: nil)
      return unless value.is_a?(String)
      if value.encoding == Encoding::UTF_8
        name = value
      else
        budget&.reserve(value.ascii_only? ? value.bytesize : value.bytesize * 4)
        name = value.encode(Encoding::UTF_8)
      end
      return unless name.valid_encoding?
      budget&.charge(:work)
      result = Prism.parse(name)
      return unless result.errors.empty? && result.value.statements.body.one?
      segments = segments(result.value.statements.body.first, budget)
      return unless segments
      joined_bytes = segments.sum(&:bytesize) + 2 * (segments.length - 1)
      budget&.reserve(joined_bytes)
      canonical = (+"").force_encoding(Encoding::UTF_8)
      segments.each_with_index do |segment, index|
        canonical << "::" if index.positive?
        canonical << segment
      end
      canonical if canonical == name
    rescue EncodingError
      nil
    end

    def self.segments(node, budget)
      parts = []
      depth = 0
      current = node
      while current
        depth += 1
        budget&.charge(:work)
        budget&.admit(:ast_depth, depth)
        case current
        when Prism::ConstantReadNode
          parts << encode_segment(current.name, budget)
          parts.reverse!
          return parts
        when Prism::ConstantPathNode
          return unless current.parent

          parts << encode_segment(current.name, budget)
          current = current.parent
        else
          return
        end
      end
    end
    private_class_method :segments

    def self.encode_segment(sym, budget)
      raw = sym.name
      return raw if raw.encoding == Encoding::UTF_8 || raw.ascii_only?

      budget&.reserve(raw.bytesize * 4)
      raw.encode(Encoding::UTF_8)
    end
    private_class_method :encode_segment
  end
end
