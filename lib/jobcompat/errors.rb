module Jobcompat
  class Error < StandardError
    attr_reader :category, :location, :diagnostics, :omitted_diagnostics, :overflow_location

    def initialize(message, category:, location: nil, diagnostics: nil, omitted_diagnostics: 0, overflow_location: nil)
      super(message)
      @category = category
      @location = location
      @diagnostics = diagnostics
      @omitted_diagnostics = omitted_diagnostics
      @overflow_location = overflow_location
    end

    def self.syntax(details, errors)
      omitted = errors.sum(&:omitted_diagnostics)
      overflow = errors.filter_map(&:overflow_location).min_by { |location| [location[:revision], location[:path], location[:line], location[:column]] }
      diagnostics = details.dup
      if omitted.positive?
        diagnostics << {category: "parse_error", location: overflow,
                        message: "#{overflow[:path]}: syntax diagnostics limit reached; #{omitted} further diagnostics omitted"}
      end
      new(diagnostics.first[:message], category: "parse_error", location: diagnostics.first[:location], diagnostics: diagnostics,
          omitted_diagnostics: omitted, overflow_location: overflow)
    end

    def self.resource_limit(message)
      new(message, category: "resource_limit")
    end

    def self.git(message)
      new(message, category: "git_error")
    end

    def self.config(message)
      new(message, category: "config_error")
    end

    def self.internal(message)
      new(message, category: "internal_error")
    end
  end
end
