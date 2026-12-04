require 'erb'
require 'json'
require 'rack'

module InfernoPlatformTemplate
  # Removes credentials from session API payloads before they reach anyone who is not the
  # session's owner (hl7au/au-fhir-inferno#248). It never changes what is stored: the
  # worker still needs the real values to run tests.
  #
  # Four layers, so a secret missed by one is caught by another:
  # 1. Inputs/outputs and headers whose name, or whose declared type, marks them secret.
  # 2. Secret fields inside JSON values and bodies (access_token, client_secret, ...).
  # 3. The same keys in form-encoded bodies and URL query strings.
  # 4. Every secret string collected from 1 and 2, replaced wherever else it appears.
  #
  # See docs/session-access-control.md, "What is redacted".
  class SessionRedaction
    MARKER = '[REDACTED]'.freeze

    CREDENTIAL_TYPES = %w[oauth_credentials auth_info].freeze

    SECRET_FIELDS = %w[
      access_token refresh_token id_token client_secret jwks password
      client_assertion code_verifier
    ].freeze

    SECRET_NAME_PATTERN =
      /secret|token|password|passwd|api[_-]?key|credential|header_value|auth|cookie|private[_-]?key|session/i

    # Query and form parameter names are matched exactly, not by SECRET_NAME_PATTERN, which
    # would also catch FHIR search parameters (author, authoredon, _page_token).
    SECRET_PARAMS = (SECRET_FIELDS + %w[token api_key apikey key secret auth_token session_token]).freeze
    # An OAuth authorization code travels only in a redirect (a Location header or a URL
    # fragment). Elsewhere `code` is a FHIR search parameter (Observation?code=...) that a
    # tester needs to read, so it is redacted only there.
    REDIRECT_PARAMS = (SECRET_PARAMS + %w[code]).freeze

    # Every scrub string is matched against every string in the payload. Session secrets
    # come first; values learnt from a payload stop here, so a payload with thousands of
    # parameters cannot make a read slow.
    MAX_SECRETS = 300

    # Fields that identify things rather than carry values. The scrub leaves them alone, so
    # a secret that happens to equal an id cannot blank the structure the client reads.
    STRUCTURAL_FIELDS = %w[
      id test_id test_group_id test_suite_id test_session_id test_run_id result result_id
      created_at updated_at status name type
    ].freeze

    # Inputs whose *value* names a header that carries a credential (the AU kits'
    # header_name/header_value pairs): the header with that name is redacted on recorded
    # requests.
    HEADER_NAME_INPUTS = %w[header_name bundle_url_header_name].freeze

    # Shorter strings are too likely to collide with ordinary text ("true", a short id).
    MIN_SCRUB_LENGTH = 8

    def self.marker?(value)
      case value
      when String then value.include?(MARKER)
      when Hash, Array then value.to_json.include?(MARKER)
      else false
      end
    end

    # Builds a redactor for one session: its stored inputs supply the secret strings to
    # scrub, its suite's input definitions supply which names are credential-typed.
    def self.for_session(test_session_id)
      session_data = Inferno::Repositories::SessionData.new.get_all_from_session(test_session_id)
      new(
        input_types: input_types_for(test_session_id),
        session_data: session_data.map { |d| { 'name' => d.name, 'value' => d.value } }
      )
    end

    def self.input_types_for(test_session_id)
      session = Inferno::Repositories::TestSessions.new.find(test_session_id)
      suite = session&.test_suite
      return {} if suite.nil?

      suite.available_inputs(session.suite_options).values.to_h do |input|
        [input.name.to_s.downcase, input.type.to_s]
      end
    rescue StandardError => e
      Inferno::Application['logger']&.warn("SessionRedaction: input types unavailable: #{e.class}: #{e.message}")
      {}
    end

    attr_reader :input_types, :secrets, :secret_header_names

    # input_types: { 'input_name' => 'oauth_credentials', ... }
    # session_data: [{ 'name' => ..., 'value' => ... }, ...]
    def initialize(input_types: {}, session_data: [])
      @input_types = input_types.transform_keys { |k| k.to_s.downcase }
      @secrets = []
      @secret_header_names = []
      session_data.each { |entry| learn_entry(entry) }
    end

    # Is the input/output/header called `name` (with declared `type`) secret?
    def secret_name?(name, type = nil)
      name = name.to_s.downcase
      type = (type || input_types[name]).to_s
      CREDENTIAL_TYPES.include?(type) ||
        name.match?(SECRET_NAME_PATTERN) ||
        secret_header_names.include?(name)
    end

    # Redacts a parsed JSON payload (Hash/Array/scalars) from any session API route.
    def redact(payload)
      collect(payload)
      scrub(redact_tree(payload))
    end

    # Redacts a JSON string, returning a JSON string. Non-JSON input is scrubbed as text.
    def redact_json_string(json)
      redact(JSON.parse(json)).to_json
    rescue JSON::ParserError
      scrub(json)
    end

    # Redacts one I/O value served raw by the results I/O route.
    def redact_io_value(name, type, value)
      collect_entry('name' => name, 'value' => value, 'type' => type)
      if !secret_name?(name, type) && (parsed = parse_json_container(value))
        collect(parsed)
        return scrub(redact_tree(parsed)).to_json
      end
      redacted = redact_entry_value(name, type, value)
      scrub(redacted.is_a?(String) ? redacted : redacted.to_json)
    end

    def secret_field?(key)
      SECRET_FIELDS.include?(key.to_s.downcase)
    end

    # A query or form parameter: the secret fields, or any name that looks secret
    # (token=, apikey=, api_key=, session=).
    def secret_param?(key, names = SECRET_PARAMS)
      names.include?(key.to_s.downcase)
    end

    # Replaces every known secret string inside strings of `payload`.
    def scrub(payload)
      case payload
      when String
        scrubbed = payload
        secrets.each { |secret| scrubbed = scrubbed.gsub(secret, MARKER) if scrubbed.include?(secret) }
        scrubbed
      when Hash then payload.to_h { |k, v| [k, STRUCTURAL_FIELDS.include?(k.to_s) ? v : scrub(v)] }
      when Array then payload.map { |v| scrub(v) }
      else payload
      end
    end

    private

    def learn_entry(entry)
      name = entry['name'].to_s.downcase
      value = entry['value']
      if HEADER_NAME_INPUTS.include?(name) && value.is_a?(String) && value.strip != ''
        @secret_header_names |= [value.strip.downcase]
      end
      collect_entry(entry)
    end

    # Walks a payload first to learn every secret it holds, so the scrub covers copies of
    # a secret elsewhere in the same payload (a token in a request URL, say).
    def collect(node)
      case node
      when Hash
        learn_entry(node) if name_value_entry?(node)
        node.each do |key, value|
          add_secret(value) if (secret_field?(key) || secret_param?(key)) && !value.is_a?(Hash) && !value.is_a?(Array)
          collect(value)
        end
      when Array then node.each { |v| collect(v) }
      when String
        parsed = parse_json_container(node)
        parsed ? collect(parsed) : collect_params(node)
      end
    end

    # Secret parameters in a form body or URL (query and fragment), so their copies
    # elsewhere are scrubbed too.
    def collect_params(text)
      return unless text.include?('=')

      text.split(/[?#&\s]/).each do |pair|
        key, value = pair.split('=', 2)
        add_secret(Rack::Utils.unescape(value.to_s)) if value && secret_param?(Rack::Utils.unescape(key.to_s))
      rescue ArgumentError
        next
      end
    end

    def collect_entry(entry)
      name = entry['name']
      value = entry['value']
      return unless secret_name?(name, entry['type'])

      parsed = structured(value)
      if parsed.is_a?(Hash)
        collect_fields(parsed)
      else
        add_secret(value.is_a?(String) ? value : value.to_json)
      end
    end

    def collect_fields(node)
      case node
      when Hash
        node.each do |key, value|
          if secret_field?(key)
            value.is_a?(String) ? add_secret(value) : add_secret(value.to_json)
          end
          collect_fields(value)
        end
      when Array then node.each { |v| collect_fields(v) }
      end
    end

    def add_secret(value)
      return unless value.is_a?(String)
      return if @secrets.size >= MAX_SECRETS

      candidates = [value]
      # A "Bearer <token>" header value: the token alone also appears elsewhere.
      candidates << value.split(/\s+/, 2).last if value.match?(/\A\S+\s+\S/)
      candidates.each do |candidate|
        candidate = candidate.strip
        next if candidate.length < MIN_SCRUB_LENGTH || candidate == MARKER

        # The secret as stored, inside a URL or form body, and inside a JSON string.
        @secrets |= [candidate, Rack::Utils.escape(candidate), ERB::Util.url_encode(candidate),
                     candidate.to_json[1..-2]].uniq
      end
      # Longest first, so a whole value is replaced before a substring of it.
      @secrets.sort_by! { |s| -s.length }
    end

    def redact_tree(node)
      case node
      when Hash
        return redact_entry(node) if name_value_entry?(node)

        node.to_h do |key, value|
          key_s = key.to_s
          if secret_field?(key_s) && !value.nil?
            [key, MARKER]
          elsif %w[request_body response_body].include?(key_s) && value.is_a?(String)
            [key, redact_body(value)]
          elsif key_s == 'url' && value.is_a?(String)
            [key, redact_url(value)]
          else
            [key, redact_tree(value)]
          end
        end
      when Array then node.map { |v| redact_tree(v) }
      else node
      end
    end

    def redact_entry(entry)
      entry.to_h do |key, value|
        if key.to_s == 'value' && entry['name'].to_s.casecmp('location').zero? && value.is_a?(String)
          [key, redact_url(value, redirect: true)]
        elsif key.to_s == 'value'
          [key, redact_entry_value(entry['name'], entry['type'], value)]
        else
          [key, redact_tree(value)]
        end
      end
    end

    def redact_entry_value(name, type, value)
      return value if value.nil?

      if secret_name?(name, type)
        # A credential object keeps its shape (the client parses it); anything else
        # secret is replaced whole.
        parsed = structured(value)
        return MARKER unless parsed.is_a?(Hash)

        redacted = redact_fields(parsed)
        value.is_a?(String) ? redacted.to_json : redacted
      elsif value.is_a?(String) && (parsed = parse_json_container(value))
        # Scrubbed before serialising: to_json escapes quotes, newlines and &<>, after which
        # a secret holding them would no longer match.
        scrub(redact_tree(parsed)).to_json
      else
        redact_tree(value)
      end
    end

    def redact_fields(node)
      case node
      when Hash
        node.to_h { |k, v| [k, secret_field?(k) && !v.nil? ? MARKER : redact_fields(v)] }
      when Array then node.map { |v| redact_fields(v) }
      else node
      end
    end

    def redact_body(body)
      if (parsed = parse_json_container(body))
        return redact_tree(parsed).to_json
      end
      return redact_form(body.strip) if form_encoded?(body.strip)

      body
    end

    # name=value pairs joined by &; values may hold whitespace (a body with a stray
    # newline or space still has to be redacted).
    def form_encoded?(body)
      body.match?(/\A[\w.%\[\]+-]+=/)
    end

    def redact_form(body, names = SECRET_PARAMS)
      body.split('&').map do |pair|
        key, = pair.split('=', 2)
        secret_param?(Rack::Utils.unescape(key.to_s), names) ? "#{key}=#{MARKER}" : pair
      end.join('&')
    end

    # redirect: the URL is a redirect target (a Location header), where `code` is an OAuth
    # authorization code rather than a FHIR search parameter.
    def redact_url(url, redirect: false)
      # Credentials in the authority: https://user:pass@host/...
      url = url.sub(%r{\A([a-z][a-z0-9+.-]*://)[^/@?#]+@}i, "\\1#{MARKER}@")
      url, fragment = url.split('#', 2)
      base, query = url.split('?', 2)
      url = query.nil? ? base : "#{base}?#{redact_form(query, redirect ? REDIRECT_PARAMS : SECRET_PARAMS)}"
      # Implicit-flow tokens arrive in the fragment (#access_token=..., #code=...).
      fragment.nil? ? url : "#{url}##{redact_form(fragment, REDIRECT_PARAMS)}"
    end

    def name_value_entry?(node)
      node.key?('name') && node.key?('value')
    end

    def structured(value)
      return value if value.is_a?(Hash) || value.is_a?(Array)
      return parse_json_container(value) if value.is_a?(String)

      nil
    end

    def parse_json_container(value)
      return nil unless value.lstrip.start_with?('{', '[')

      parsed = JSON.parse(value)
      parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : nil
    rescue JSON::ParserError
      nil
    end
  end
end
