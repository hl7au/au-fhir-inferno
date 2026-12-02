# The public feedback reference: a one-way, trace-searchable stand-in for a test
# session ID. Inferno's API is unauthenticated, so anyone holding a session ID can
# read that session's requests, bearer tokens included. A public issue therefore
# carries this reference and never the ID.
#
# Session IDs are 64 random bits (Base62 of SecureRandom.random_number(2**64) in
# inferno_core's test_sessions repository). A fast unsalted hash would let one
# offline search over that space test every published reference at once. PBKDF2
# with a fixed, versioned salt keeps the derivation deterministic, so the web and
# worker processes agree without sharing a secret, and makes each guess cost a
# measured 13 ms or so instead of well under a microsecond. Ruby's OpenSSL binding
# holds the GVL for the whole derivation, so the web intake derives only after its
# rate limits admit a request.
#
# The web intake (feedback_intake.rb) and the worker's span attributes
# (test_tracing.rb) both call FeedbackReference.for, so the two cannot drift.
require 'openssl'

module InfernoPlatformTemplate
  module FeedbackReference
    PREFIX = 'fb2-'.freeze
    SALT = 'au-inferno-feedback:v2'.freeze
    # About 13 ms per derivation on an Apple M2 Pro core (Ruby 3.3, OpenSSL 3.5). That
    # still makes an offline search of the 64-bit ID space cost thousands of GPU-years
    # across many published references, while keeping the GVL hold short on the web
    # intake, which derives once per preview and submission.
    ITERATIONS = 100_000
    LENGTH = 12
    CACHE_SIZE = 256

    @cache = {}
    @mutex = Mutex.new

    class << self
      # Returns "fb2-" followed by 24 hex characters, or nil without a session ID.
      # Memoised per ID in a small LRU cache: the worker asks once per span.
      def for(session_id)
        id = session_id.to_s
        return nil if id.empty?

        cached = @mutex.synchronize do
          value = @cache.delete(id)
          @cache[id] = value if value
          value
        end
        return cached if cached

        reference = derive(id)
        @mutex.synchronize do
          @cache[id] = reference
          @cache.shift while @cache.size > CACHE_SIZE
        end
        reference
      end

      def clear_cache!
        @mutex.synchronize { @cache.clear }
      end

      private

      def derive(id)
        digest = OpenSSL::KDF.pbkdf2_hmac(id, salt: SALT, iterations: ITERATIONS, length: LENGTH, hash: 'sha256')
        "#{PREFIX}#{digest.unpack1('H*')}"
      end
    end
  end
end
