require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require_relative "../lib/jobcompat"

# The JSON layout a report must have, written independently of the product
# writer and of the installed json library: two-space indentation, one member
# per line, empty arrays and objects on one line, scalars in JSON.generate
# form. JSON.pretty_generate shares this layout only from json 2.9.
module JsonLayout
  class << self
    def pretty_json(value, depth = 0)
      case value
      when Hash
        return "{}" if value.empty?

        "{\n" + value.map { |key, item| member(key.to_s, item, depth) }.join(",\n") + "\n" + ("  " * depth) + "}"
      when Array
        return "[]" if value.empty?

        "[\n" + value.map { |item| ("  " * (depth + 1)) + pretty_json(item, depth + 1) }.join(",\n") + "\n" + ("  " * depth) + "]"
      else
        JSON.generate(value)
      end
    end

    private

    def member(key, item, depth)
      ("  " * (depth + 1)) + JSON.generate(key) + ": " + pretty_json(item, depth + 1)
    end
  end
end
