# frozen_string_literal: true

module K9o
  # Says why a compiled library that ships with the gem is not usable here. +cause+ is the message of the +LoadError+.
  module NativeLoad
    def self.message(what, cause)
      "#{what} could not be loaded: #{cause}"
    end

    def self.recommendation(cause)
      if cause.to_s.include?('GLIBC_')
        "This system's C library (glibc) is older than the library needs. Use a newer Linux release; the versions are " \
          'under Requirements in the README.'
      else
        'Install the platform-specific k9o gem and the ffi gem; the supported systems are under Requirements in the README.'
      end
    end
  end
  private_constant :NativeLoad
end
