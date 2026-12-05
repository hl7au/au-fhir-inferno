require 'digest'
require 'rack'
require 'securerandom'

module InfernoPlatformTemplate
  # Who may do what to a test session (hl7au/au-fhir-inferno#248).
  #
  # The browser or API client that creates a session receives a random owner key; the
  # server stores only its SHA-256 digest in `session_owners`. A request proves ownership
  # by presenting the key, in the `inferno_session_keys` cookie (browsers) or the
  # `X-Inferno-Session-Key` header (scripts). Holding the session ID alone, which is all a
  # share link carries, makes a request a viewer. See docs/session-access-control.md.
  module SessionAccess
    COOKIE_NAME = 'inferno_session_keys'.freeze
    # Over https the cookie carries the __Host- prefix: the browser then refuses it unless
    # it is Secure, Path=/ and set by this exact host, so a sibling subdomain cannot plant
    # or overwrite it. Plain http (local compose) cannot use the prefix.
    SECURE_COOKIE_NAME = "__Host-#{COOKIE_NAME}".freeze
    HEADER_ENV_KEY = 'HTTP_X_INFERNO_SESSION_KEY'.freeze
    TABLE = :session_owners

    # 60 entries of "<11-char id>:<43-char key>" plus separators stay under 3.5 kB of
    # cookie, inside the 4 kB per-cookie limit browsers enforce.
    MAX_COOKIE_ENTRIES = 60
    ENTRY_SEPARATOR = '|'.freeze
    # The retention purge (DeleteOldSessions) removes a session nine weeks after its last
    # run; the cookie outlives that slightly so ownership never expires first.
    COOKIE_MAX_AGE = 70 * 24 * 60 * 60

    LEVELS = %i[owner viewer legacy].freeze

    module_function

    def db
      Inferno::Application['db.connection']
    end

    def digest(key)
      Digest::SHA256.hexdigest(key.to_s)
    end

    # Mints and records an owner key for a new session; returns the key in clear. Called
    # once per session, right after it is created.
    def mint!(test_session_id)
      key = SecureRandom.urlsafe_base64(32)
      db[TABLE].insert(test_session_id:, key_digest: digest(key), created_at: Time.now.utc)
      key
    end

    def stored_digest(test_session_id)
      db[TABLE].where(test_session_id: test_session_id.to_s).get(:key_digest)
    end

    # :owner when the request presents the session's key, :viewer when the session has an
    # owner record and the request does not present its key, :legacy when the session
    # predates this change and has no owner record at all.
    def level(env_or_request, test_session_id)
      env = env_or_request.respond_to?(:env) ? env_or_request.env : env_or_request
      stored = stored_digest(test_session_id)
      return :legacy if stored.nil?

      presented_keys(env, test_session_id).each do |key|
        return :owner if Rack::Utils.secure_compare(digest(key), stored)
      end
      :viewer
    end

    def owner?(env_or_request, test_session_id)
      level(env_or_request, test_session_id) == :owner
    end

    def presented_keys(env, test_session_id)
      keys = []
      header = env[HEADER_ENV_KEY].to_s.strip
      keys << header unless header.empty?
      cookie_entries(env).each { |id, key| keys << key if id == test_session_id.to_s }
      keys
    end

    # [[session_id, key], ...], newest first, as the browser sent them.
    def cookie_entries(env)
      # The __Host- cookie can only have been set over https by this host, so it is
      # trusted whenever present (a proxy chain can make ssl? read false). The plain name
      # counts only over http, where a __Host- cookie cannot exist.
      request = Rack::Request.new(env)
      cookies = request.cookies
      raw = cookies[SECURE_COOKIE_NAME] || (request.ssl? ? nil : cookies[COOKIE_NAME])
      raw = raw.to_s
      raw.split(ENTRY_SEPARATOR).filter_map do |entry|
        id, key = entry.split(':', 2)
        [id, key] if id.present? && key.present?
      end
    end

    # Adds the new session's key to the front of the browser's key cookie, dropping the
    # oldest entries past the cap, and sets it on the response.
    def remember_in_cookie(env, response, test_session_id, key)
      entries = cookie_entries(env).reject { |id, _| id == test_session_id.to_s }
      entries.unshift([test_session_id.to_s, key])
      value = entries.first(MAX_COOKIE_ENTRIES).map { |id, k| "#{id}:#{k}" }.join(ENTRY_SEPARATOR)

      secure = Rack::Request.new(env).ssl?
      response.set_cookie(
        secure ? SECURE_COOKIE_NAME : COOKIE_NAME,
        value:,
        path: '/',
        max_age: COOKIE_MAX_AGE.to_s,
        httponly: true,
        same_site: :lax,
        secure:
      )
    end

    # Legacy sessions keep open writes by default so nobody is locked out of a session
    # created before this change. LEGACY_SESSION_WRITES=closed makes them read-only.
    def legacy_writes_open?
      ENV.fetch('LEGACY_SESSION_WRITES', 'open').strip.casecmp('closed') != 0
    end

    def write_allowed?(level)
      level == :owner || (level == :legacy && legacy_writes_open?)
    end
  end
end
