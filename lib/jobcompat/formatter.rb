require "json"
require_relative "limits"

module Jobcompat
  module Formatter
    CONTROL = /[[:cntrl:]\p{Cf}]/
    JSON_ESCAPE = /["\\\x00-\x1f]/
    # JSON.generate writes UTF-8 text as its own bytes and converts any other text to UTF-8.
    JSON_UNCONVERTED = [Encoding::UTF_8].freeze
    CONVERTED_WINDOW = 4096
    SHORT_JSON = {"\b" => "\\b", "\f" => "\\f", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t"}.freeze
    BYTE_ESCAPES = (0x80..0xFF).map { |byte| "\\x#{format("%02X", byte)}" }.freeze

    class << self
      def json(envelope, budget: Budget.new)
        buffer = +""
        write_json(buffer, envelope, 0, budget)
        emit(buffer, "\n", budget)
      end

      def primitive(value)
        case value
        when Array then value.map { |item| primitive(item) }
        when Hash then value.transform_values { |item| primitive(item) }
        when Location then value.as_json
        else value
        end
      end

      def text(envelope, explanations: nil, policy: nil, budget: Budget.new)
        buffer = +""
        line = lambda do |value|
          # A line is counted and its escaped size admitted before the
          # escaped text is generated.
          text = value.to_s
          budget.charge(:output_bytes, escaped_bytes(text) + 1)
          budget.charge(:output_entries)
          buffer << safe_line(text) << "\n"
        end
        if envelope[:status] == "failed"
          if envelope[:diagnostics].empty?
            emit(buffer, "\n", budget)
          else
            envelope[:diagnostics].each { |item| line.call("#{item[:category]}: #{item[:message]}") }
          end
          return buffer
        end
        base = envelope[:comparison][:base]
        head = envelope[:comparison][:head]
        summary = envelope[:summary]
        line.call("jobcompat #{VERSION}")
        line.call("Comparing #{base[:ref]} (#{base[:sha][0, 7]}) -> #{head[:ref]} (#{head[:sha][0, 7]})")
        line.call("Deployment model: rolling")
        line.call(policy) if policy
        line.call("")
        if envelope[:findings].empty?
          line.call(summary[:warnings].positive? ? "PASS WITH WARNINGS" : "PASS: no compatibility errors or warnings found.")
        else
          envelope[:findings].each do |finding|
            line.call("#{finding[:severity].upcase} #{finding[:rule_id]} #{finding[:worker] || '(unknown worker)'}")
            line.call("  #{finding[:message]}")
            line.call("  Revisions: #{finding[:revisions].join(', ')}")
            line.call("  Reason: #{finding[:unknown_reason]}") if finding[:unknown_reason]
            line.call("  Affected directions:")
            finding[:directions].each { |direction| line.call("    #{direction_label(direction)}") }
            line.call("  Risk: #{finding[:risk]}")
            finding[:locations].each do |location|
              line.call("  #{location.revision} #{location.path}:#{location.line}:#{location.column} (#{location.role})")
            end
            explanation = explanations && explanations[finding]
            if explanation
              line.call("  Explanation:")
              line.call("    Evidence:")
              explanation.evidence.each { |fact| line.call("      #{fact}") }
              line.call("    Decision:")
              line.call("      #{explanation.decision}")
              line.call("    Boundary:")
              line.call("      #{explanation.boundary}")
            end
            line.call("  Suggested migration:")
            finding[:remediation].each_with_index { |step, index| line.call("    #{index + 1}. #{step}") }
            line.call("")
          end
          line.call("PASS WITH WARNINGS") if summary[:errors].zero?
        end
        unless envelope[:suppressions].empty?
          line.call("Suppressed findings:")
          envelope[:suppressions].each { |item| line.call("  #{item[:rule_id]} #{item[:worker]} (#{item[:finding_count]}): #{item[:reason]}") }
          line.call("")
        end
        line.call("Summary: #{summary[:errors]} #{summary[:errors] == 1 ? 'error' : 'errors'}, #{summary[:warnings]} #{summary[:warnings] == 1 ? 'warning' : 'warnings'}, #{summary[:suppressed]} suppressed")
        buffer
      end

      # UTF-8 and ASCII-only text is scanned as it is. Any other text is
      # converted to UTF-8 first, the same conversion the JSON report applies,
      # so a reference or path tagged with a single-byte locale is reported as
      # the typed failure it is instead of failing the scan. Bytes that cannot
      # be read as a character are written as `\xNN`.
      def safe_line(line)
        line = line.to_s
        return escape_controls(line) if scan_ready?(line)
        return escape_controls(opaque_text(line)) if opaque?(line)

        escape_controls(line.encode(Encoding::UTF_8))
      rescue EncodingError
        # Text that does not convert in one step is written as its measure
        # chose it: through whole characters, or as its bytes when its
        # characters do not convert.
        escape_controls(recovered_text(line))
      rescue ArgumentError
        raise if line.valid_encoding?

        escape_controls(opaque_text(line))
      end

      # Measures what `safe_line` will produce for a line without building it.
      def escaped_bytes(line)
        return scan_bytes(line) if scan_ready?(line)
        return opaque_line_bytes(line) if opaque?(line)

        converted_line_bytes(line)
      rescue EncodingError, ArgumentError
        unconverted_line_bytes(line)
      end

      # Measures what JSON.generate will produce for one scalar without
      # building it: a string costs its quotes and the longest escape each
      # matched character needs, text the generator converts to UTF-8 is
      # measured through that conversion, and bytes that cannot be read as a
      # character are measured as the `\xNN` they are written as; any other
      # scalar is small and generated.
      def json_bytes(value)
        return JSON.generate(value).bytesize unless value.is_a?(String)
        return opaque_json_bytes(value) if opaque?(value)

        return converted_bytes(value) unless value.ascii_only? || JSON_UNCONVERTED.include?(value.encoding)

        bytes = value.bytesize + 2
        offset = 0
        while (match = JSON_ESCAPE.match(value, offset))
          character = match[0]
          bytes += SHORT_JSON.key?(character) || character == "\"" || character == "\\" ? 1 : 5
          offset = match.end(0)
        end
        bytes
      rescue ArgumentError, Encoding::CompatibilityError
        # Text its own encoding cannot scan is measured through the conversion the generator applies to it.
        converted_bytes(value)
      end

      def direction_label(value)
        {"base_to_head" => "base producer -> HEAD consumer", "head_to_base" => "HEAD producer -> base consumer",
         "head_to_head" => "HEAD producer -> HEAD consumer"}.fetch(value)
      end

      private

      def escape(character)
        character.ord <= 0xFF ? format("\\x%02X", character.ord) : format("\\u{%04X}", character.ord)
      end

      def escape_controls(text)
        text.gsub(CONTROL) { |character| escape(character) }
      end

      def scan_ready?(line)
        line.encoding == Encoding::UTF_8 || line.ascii_only?
      end

      def scan_bytes(text)
        bytes = text.bytesize
        offset = 0
        while (match = CONTROL.match(text, offset))
          character = match[0]
          bytes += escape(character).bytesize - character.bytesize
          offset = match.end(0)
        end
        bytes
      end

      # Text in another encoding is converted to UTF-8 one bounded window at a
      # time and every window is scanned, so no converted copy of the line is
      # built before the line is admitted; `safe_line` then converts the
      # admitted line in one step and writes the same bytes.
      def converted_line_bytes(line)
        converter = Encoding::Converter.new(line.encoding, Encoding::UTF_8, partial_input: true)
        bytes = 0
        offset = 0
        while offset < line.bytesize
          window = line.byteslice(offset, CONVERTED_WINDOW)
          bytes += scan_bytes(converter.convert(window))
          offset += window.bytesize
        end
        bytes + scan_bytes(converter.finish)
      end

      # Measures the text its windows did not convert as `safe_line` writes
      # it: text that is not valid in its encoding, or whose characters do not
      # convert, as its bytes; other text through one converter fed whole
      # characters one bounded batch at a time, because a converter may lose a
      # character cut at a window edge. The text is never converted whole
      # before it is admitted.
      def unconverted_line_bytes(line)
        return opaque_line_bytes(line) unless line.valid_encoding?

        character_line_bytes(line)
      rescue EncodingError, ArgumentError
        # Text whose characters do not convert, in any batch or at the end,
        # and text that has no converter is measured as its bytes.
        opaque_line_bytes(line)
      end

      def character_line_bytes(line)
        converter = Encoding::Converter.new(line.encoding, Encoding::UTF_8, partial_input: true)
        bytes = 0
        each_character_batch(line) { |batch| bytes += scan_bytes(converter.convert(batch)) }
        bytes + scan_bytes(converter.finish)
      end

      # Yields the text one batch of whole characters at a time, each batch no
      # longer than a window, so no character is cut at a batch edge and no
      # copy of the text is built before the text is admitted.
      def each_character_batch(text)
        batch = +"".b
        text.each_char do |character|
          if !batch.empty? && batch.bytesize + character.bytesize > CONVERTED_WINDOW
            yield batch.force_encoding(text.encoding)
            batch = +"".b
          end
          batch << character.b
        end
        yield batch.force_encoding(text.encoding) unless batch.empty?
      end

      # Converts the whole text to UTF-8 through one converter fed whole
      # characters, so no character is cut. Only an admitted text is converted
      # this way: the result is the output itself.
      def character_line(text)
        converter = Encoding::Converter.new(text.encoding, Encoding::UTF_8, partial_input: true)
        converted = +"".b
        each_character_batch(text) { |batch| converted << converter.convert(batch).b }
        converted << converter.finish.b
        converted.force_encoding(Encoding::UTF_8)
      end

      # The text as it is written when it does not convert in one step,
      # chosen as its measure chose it: text that is not valid in its
      # encoding, or whose characters do not convert, as its bytes; other text
      # converted through whole characters. Only an admitted text reaches
      # this point.
      def recovered_text(text)
        return opaque_text(text) unless text.valid_encoding?

        converted = character_line(text)
        converted.valid_encoding? ? converted : opaque_text(text)
      rescue EncodingError
        opaque_text(text)
      end

      # JSON.generate converts UTF-16, stateful and single-byte locale text to
      # UTF-8 before it escapes it. The conversion is measured one bounded
      # window at a time, so no converted copy of the text is built before the
      # text is admitted.
      def converted_bytes(value)
        converter = Encoding::Converter.new(value.encoding, Encoding::UTF_8, partial_input: true)
        bytes = 2
        offset = 0
        while offset < value.bytesize
          window = value.byteslice(offset, CONVERTED_WINDOW)
          bytes += JSON.generate(converter.convert(window)).bytesize - 2
          offset += window.bytesize
        end
        bytes + JSON.generate(converter.finish).bytesize - 2
      rescue EncodingError, JSON::GeneratorError
        unconverted_bytes(value)
      end

      # Binary text carries bytes, not characters.
      def opaque?(text)
        text.encoding == Encoding::ASCII_8BIT && !text.ascii_only?
      end

      # Writes every byte outside ASCII as `\xNN`, the notation `escape` uses,
      # without reading the bytes as any character set.
      def opaque_text(text)
        text.b.gsub(/[\x80-\xFF]/n) { |byte| BYTE_ESCAPES[byte.getbyte(0) & 0x7F] }
      end

      # Bytes written as `\xNN` are measured one bounded window at a time, so
      # no display copy of the text is built before it is admitted.
      def opaque_line_bytes(line)
        bytes = 0
        offset = 0
        while offset < line.bytesize
          window = line.byteslice(offset, CONVERTED_WINDOW)
          bytes += scan_bytes(opaque_text(window))
          offset += window.bytesize
        end
        bytes
      end

      def opaque_json_bytes(value)
        bytes = 2
        offset = 0
        while offset < value.bytesize
          window = value.byteslice(offset, CONVERTED_WINDOW)
          bytes += JSON.generate(opaque_text(window)).bytesize - 2
          offset += window.bytesize
        end
        bytes
      end

      # Measures the text its windows did not convert as `json_scalar` writes
      # it: text that is not valid in its encoding, or whose characters do not
      # convert, as its bytes; other text through one converter fed whole
      # characters one bounded batch at a time, so no character is cut. The
      # text is never generated whole before it is admitted.
      def unconverted_bytes(value)
        return opaque_json_bytes(value) unless value.valid_encoding?

        character_bytes(value)
      rescue EncodingError, JSON::GeneratorError
        # Text whose characters do not convert, in any batch or at the end,
        # and text that has no converter is measured as its bytes.
        opaque_json_bytes(value)
      end

      def character_bytes(value)
        converter = Encoding::Converter.new(value.encoding, Encoding::UTF_8, partial_input: true)
        bytes = 2
        each_character_batch(value) { |batch| bytes += JSON.generate(converter.convert(batch)).bytesize - 2 }
        bytes + JSON.generate(converter.finish).bytesize - 2
      end

      # JSON text for one admitted string, chosen as its measure chose it, so
      # that what is written does not depend on how the JSON library version
      # installed treats text it has to convert: text that needs no conversion
      # as it is, other text converted to UTF-8 first, and text that is not
      # valid, binary, or does not convert as the `\xNN` of its bytes.
      def json_scalar(value)
        return JSON.generate(value) unless value.is_a?(String)

        JSON.generate(json_text(value))
      rescue JSON::GeneratorError
        # Text the generator still refuses holds ASCII only, so its bytes are
        # the same text; the refusal of a converted text has no instance.
        JSON.generate(opaque_text(value))
      end

      def json_text(value)
        return opaque_text(value) unless value.valid_encoding?
        return opaque_text(value) if opaque?(value)
        return value if scan_ready?(value)

        begin
          value.encode(Encoding::UTF_8)
        rescue EncodingError
          recovered_text(value)
        end
      end

      def write_json(buffer, value, depth, budget)
        value = value.as_json if value.is_a?(Location)
        case value
        when Hash
          budget.charge(:output_entries)
          return emit(buffer, "{}", budget) if value.empty?
          emit(buffer, "{\n", budget)
          last = value.length - 1
          value.each_with_index do |(key, item), index|
            emit(buffer, "  " * (depth + 1), budget)
            key_text = key.to_s
            budget.charge(:output_bytes, json_bytes(key_text))
            buffer << JSON.generate(key_text)
            emit(buffer, ": ", budget)
            write_json(buffer, item, depth + 1, budget)
            emit(buffer, index == last ? "\n" : ",\n", budget)
          end
          emit(buffer, "  " * depth, budget)
          emit(buffer, "}", budget)
        when Array
          budget.charge(:output_entries)
          return emit(buffer, "[]", budget) if value.empty?
          emit(buffer, "[\n", budget)
          last = value.length - 1
          value.each_with_index do |item, index|
            emit(buffer, "  " * (depth + 1), budget)
            write_json(buffer, item, depth + 1, budget)
            emit(buffer, index == last ? "\n" : ",\n", budget)
          end
          emit(buffer, "  " * depth, budget)
          emit(buffer, "]", budget)
        else
          budget.charge(:output_entries)
          budget.charge(:output_bytes, json_bytes(value))
          buffer << json_scalar(value)
        end
      end

      def emit(buffer, chunk, budget)
        budget.charge(:output_bytes, chunk.bytesize)
        buffer << chunk
      end
    end
  end
end
