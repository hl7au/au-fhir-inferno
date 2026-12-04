require 'uri'
require_relative 'session_access'
require_relative 'session_redaction'

module InfernoPlatformTemplate
  # Enforces SessionAccess on inferno_core 1.6's web controllers by prepending a policy to
  # each one (hl7au/au-fhir-inferno#248). Every controller class inferno_core defines must
  # appear in POLICIES; apply! raises at boot if one is missing, and the route spec does
  # the same, so an inferno_core upgrade that adds a route cannot ship unclassified.
  #
  # Remove once inferno_core ships an equivalent server-side access model (draft upstream
  # issue: docs/upstream/inferno-core-session-access-issue.md).
  module SessionAccessPatch
    C = 'Inferno::Web::Controllers'.freeze

    # :open      no session data, or nothing secret in it; unchanged.
    # :create    creates a session; mints its owner key.
    # :client    the HTML client page; a viewer's page is put into read-only mode.
    # :read      returns session data; redacted unless the request is the owner.
    # :write     changes a session; owner only (legacy sessions: see SessionAccess).
    POLICIES = {
      "#{C}::TestSessions::Create" => :create,
      "#{C}::TestSessionFormPostController" => :create,
      "#{C}::TestSessions::Show" => :open,
      "#{C}::TestSessions::ClientShow" => :client,
      "#{C}::TestSessions::LastTestRun" => :read,
      "#{C}::TestSessions::Results::Index" => :read,
      "#{C}::TestSessions::Results::IoValue" => :read,
      "#{C}::TestSessions::SessionData::Index" => :read,
      "#{C}::TestSessions::SessionData::ApplyPreset" => :write,
      "#{C}::TestRuns::Create" => :write,
      "#{C}::TestRuns::Destroy" => :write,
      "#{C}::TestRuns::Show" => :read,
      "#{C}::TestRuns::Results::Index" => :read,
      "#{C}::Requests::Show" => :read,
      "#{C}::TestSuites::Index" => :open,
      "#{C}::TestSuites::Show" => :open,
      "#{C}::TestSuites::CheckConfiguration" => :open,
      "#{C}::TestSuites::Requirements::Index" => :open,
      "#{C}::Requirements::Show" => :open
    }.freeze

    # Base classes, not routes.
    NOT_ROUTES = ["#{C}::Controller"].freeze

    CROSS_SITE_BODY = { error: 'Cross-site requests cannot change a test session.' }.to_json.freeze

    FORBIDDEN_BODY = {
      error: 'Only the session owner can change this test session. ' \
             'Create your own session to run tests.'
    }.to_json.freeze

    module_function

    def controller_classes
      Inferno::Web::Controllers.constants(false).flat_map { |name| walk(Inferno::Web::Controllers.const_get(name)) }
        .reject { |klass| NOT_ROUTES.include?(klass.name) }
        .uniq
    end

    def walk(const)
      case const
      when Class then const < Hanami::Action ? [const] : []
      when Module then const.constants(false).flat_map { |name| walk(const.const_get(name)) }
      else []
      end
    end

    def unclassified_controllers
      controller_classes.map(&:name) - POLICIES.keys
    end

    def apply!
      missing = unclassified_controllers
      raise "SessionAccessPatch: no access policy for #{missing.join(', ')}" if missing.any?

      POLICIES.each do |class_name, policy|
        klass = Object.const_get(class_name)
        next if klass.ancestors.include?(MODULES.fetch(policy))

        klass.prepend(MODULES.fetch(policy))
        klass.prepend(SessionScope) unless policy == :open || klass.ancestors.include?(SessionScope)
      end
      Inferno::Repositories::TestSessions.prepend(CreatedSessionTracking)
      Inferno::Utils::Middleware::RequestLogger.prepend(BodylessRequestLogging)
      true
    end

    # Which session a request is about, for each controller that needs one.
    module SessionScope
      def target_session_id(req)
        case self.class.name
        when /TestRuns::Create\z/
          req.params[:test_session_id]
        when /TestRuns::(Show|Destroy|Results::Index)\z/
          Inferno::Repositories::TestRuns::Model.where(id: req.params[:id].to_s).get(:test_session_id)
        when /Requests::Show\z/
          Inferno::Repositories::Requests::Model.where(id: req.params[:id].to_s).get(:test_session_id)
        else
          req.params[:id]
        end
      end

      def session_exists?(test_session_id)
        test_session_id.is_a?(String) && test_session_id != '' &&
          !Inferno::Repositories::TestSessions::Model.where(id: test_session_id).empty?
      end

      # A session ID from a JSON body can be any JSON value. inferno_core passes it to
      # Sequel, which reads an array as `id IN (...)` and finds the session, so anything
      # but a string would slip past a lookup that does not match core's. Refuse it.
      def require_string_id!(res, test_session_id)
        return if test_session_id.nil? || test_session_id.is_a?(String)

        res.format = :json
        halt 400, { error: 'test_session_id must be a string' }.to_json
      end
    end

    module Open
    end

    # Records which session the current request just created, so the create controllers
    # can mint its owner key without re-parsing their (large) serialized response.
    module CreatedSessionTracking
      def create(...)
        session = super
        Thread.current[:inferno_created_session_id] = session&.id
        session
      end
    end

    module Create
      # Minting happens in `ensure` because the form POST answers with redirect_to, which
      # throws :halt past any code after `super`. A session that was created and then
      # failed (an unknown preset) still gets a key, so it is never left ownerless.
      def handle(req, res)
        Thread.current[:inferno_created_session_id] = nil
        super
      ensure
        session_id = Thread.current[:inferno_created_session_id]
        Thread.current[:inferno_created_session_id] = nil
        finish_create(req, res, session_id) if session_id
      end

      def finish_create(req, res, session_id)
        key = SessionAccess.mint!(session_id)
        SessionAccess.remember_in_cookie(req.env, res, session_id, key)
        add_owner_key_to_json(res, key) if res.status == 200 && !browser_request?(req.env)
      end

      # Browsers send Sec-Fetch-Site on every request; scripts do not (Node's fetch sends
      # Sec-Fetch-Mode but not Sec-Fetch-Site). A browser keeps the key only in the
      # HttpOnly cookie, out of reach of page JavaScript.
      def browser_request?(env)
        env.key?('HTTP_SEC_FETCH_SITE')
      end

      # Scripts that create sessions over the API get the key in the response; they send
      # it back as X-Inferno-Session-Key. Inserted as text so the suite tree, which can be
      # megabytes, is not parsed and re-serialized.
      def add_owner_key_to_json(res, key)
        body = res.body.join
        return unless body.start_with?('{')

        res.body = "{\"owner_key\":#{key.to_json},#{body.delete_prefix('{')}"
      end
    end

    module Write
      def handle(req, res)
        session_id = target_session_id(req)
        require_string_id!(res, session_id)
        return super unless session_exists?(session_id)

        res.format = :json
        halt 403, CROSS_SITE_BODY if cross_site?(req.env)
        level = SessionAccess.level(req.env, session_id)
        halt 403, FORBIDDEN_BODY unless SessionAccess.write_allowed?(level)

        reconcile_redacted_inputs(req, session_id, level) if self.class.name.end_with?('TestRuns::Create')
        super
      end

      # CSRF. The SameSite=Lax cookie already stays off cross-site writes, but a sibling
      # origin on the same site (another *.hl7.org.au host, a preview) counts as
      # same-site and could post a form-encoded run. A browser says where a request came
      # from in Sec-Fetch-Site and Origin; anything but this origin is refused. Scripts
      # send neither and are unaffected.
      #
      # Sec-Fetch-Site decides when present (every current browser sends it). Otherwise
      # Origin is compared by host only: TLS ends at the ingress, so the scheme Rack sees
      # need not match the browser's.
      def cross_site?(env)
        fetch_site = env['HTTP_SEC_FETCH_SITE']
        return !%w[same-origin none].include?(fetch_site) if fetch_site

        origin = env['HTTP_ORIGIN']
        return false if origin.nil? || origin.empty?

        origin_host = URI.parse(origin).host
        origin_host.nil? || origin_host.casecmp(Rack::Request.new(env).host.to_s) != 0
      rescue URI::InvalidURIError
        true
      end

      # A client that loaded redacted values can send "[REDACTED]" back. An owner keeps
      # the stored secret. In a legacy session, where anyone with the ID may run, stored
      # secrets are never reused: the run gets only what this request supplies.
      def reconcile_redacted_inputs(req, session_id, level)
        # Legacy: clear first, whatever shape the inputs take.
        clear_stored_secrets(session_id) if level == :legacy

        inputs = req.params[:inputs]
        return unless inputs.is_a?(Array)

        stored = Inferno::Repositories::SessionData::Model.where(test_session_id: session_id.to_s)
          .select_hash(:name, :value)

        inputs.reject! do |input|
          next true unless input.is_a?(Hash)
          next false unless SessionRedaction.marker?(input[:value])

          name = input[:name].to_s.downcase
          level == :owner ? restore_marked(input, stored[name]) : strip_marked(input)
        end
      end

      # Returns true when the input should be dropped.
      def restore_marked(input, stored_value)
        stored_struct = parse_object(stored_value)
        given_struct = input[:value].is_a?(Hash) ? input[:value].transform_keys(&:to_s) : parse_object(input[:value])
        if stored_struct && given_struct
          merged = given_struct.to_h do |k, v|
            [k, SessionRedaction.marker?(v) ? stored_struct[k] : v]
          end
          input[:value] = merged.to_json
          false
        elsif stored_value.nil?
          true
        else
          input[:value] = stored_value
          false
        end
      end

      def strip_marked(input)
        given_struct = input[:value].is_a?(Hash) ? input[:value].transform_keys(&:to_s) : parse_object(input[:value])
        return true if given_struct.nil?

        input[:value] = given_struct.reject { |_, v| SessionRedaction.marker?(v) }.to_json
        false
      end

      # Every stored secret goes before the run; inferno_core's persist_inputs then saves
      # whatever this request really supplies. Clearing unconditionally, rather than only
      # what the request omits, leaves no way to keep a stored secret by naming it in a
      # form core ignores (another case, an unknown name).
      def clear_stored_secrets(session_id)
        # A run in flight still needs them; core refuses this one with 409.
        return if Inferno::Repositories::TestRuns.new.active_test_run_for_session?(session_id)

        redaction = SessionRedaction.new(input_types: SessionRedaction.input_types_for(session_id))
        rows = Inferno::Repositories::SessionData::Model.where(test_session_id: session_id)
        names = rows.select_map(:name).select { |name| redaction.secret_name?(name) }
        rows.where(name: names).delete if names.any?
      end

      def parse_object(value)
        return nil unless value.is_a?(String)

        parsed = JSON.parse(value)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError
        nil
      end
    end

    module Read
      def handle(req, res)
        session_id = target_session_id(req)
        require_string_id!(res, session_id)
        super
        return unless res.status == 200

        # Owner and viewer get different bodies at the same URL: no shared cache may
        # serve one to the other.
        res.headers['Cache-Control'] = 'no-store'
        res.headers['Vary'] = 'Cookie, X-Inferno-Session-Key'
        return unless session_exists?(session_id)
        return if SessionAccess.level(req.env, session_id) == :owner

        redact_response(req, res, session_id)
      end

      def redact_response(req, res, session_id)
        body = res.body.join
        return if body.empty?

        redaction = SessionRedaction.for_session(session_id)
        res.body =
          if self.class.name.end_with?('Results::IoValue')
            redaction.redact_io_value(req.params[:name], io_type(req), body)
          else
            redaction.redact_json_string(body)
          end
      end

      # The type recorded with the result's input or output, which marks credential types
      # even when the name does not.
      def io_type(req)
        result = Inferno::Repositories::Results.new.find(req.params[:result_id].to_s)
        io = result&.public_send(req.params[:type] == 'outputs' ? :outputs : :inputs)
        io&.find { |entry| entry['name'] == req.params[:name] }&.dig('type')
      rescue StandardError
        nil
      end
    end

    module Client
      def handle(req, res)
        super
        return unless res.status == 200

        # Owner and viewer get different HTML at the same URL.
        res.headers['Cache-Control'] = 'no-store'
        res.headers['Vary'] = 'Cookie'
        session_id = req.params[:id]
        return unless session_exists?(session_id)
        return unless SessionAccess.level(req.env, session_id) == :viewer

        body = res.body.join
        res.body = body.sub('<head>', "<head>#{VIEW_ONLY_SCRIPT}")
      end

      # The web client decides read-only mode from "/view" in the URL fragment, which the
      # server never sees. A viewer's page gets it added before the client starts, so the
      # viewer sees the read-only UI rather than run buttons the server will refuse.
      # Without this, a tester who opens their own session in another browser (a second
      # laptop, a private window, cleared cookies) sees Read Only with no reason given.
      VIEW_ONLY_MESSAGE = 'Read only: this browser did not create this test session, so it can see ' \
                          'results but cannot change inputs or run tests. Ownership stays with the ' \
                          'browser that created the session. To run tests here, start a new session.'

      VIEW_ONLY_SCRIPT = <<~HTML.gsub(/\n\s*/, '').freeze
        <script>(function(){
          var parts = location.hash.replace(/^#/, '').split('/').filter(Boolean);
          if (parts.indexOf('view') !== -1) return;
          var suite = location.pathname.split('/').filter(Boolean).slice(-2)[0];
          if (parts.length === 0) parts.push(suite);
          history.replaceState(null, '', location.pathname + location.search + '#' + parts.join('/') + '/view');
          document.addEventListener('DOMContentLoaded', function(){
            var b = document.createElement('div');
            b.id = 'inferno-view-only-banner';
            b.setAttribute('role', 'status');
            b.style.cssText = 'position:sticky;top:0;z-index:2000;padding:8px 16px;background:#fff4e5;' +
              'color:#663c00;border-bottom:1px solid #ffb74d;font:14px/1.4 Roboto,Arial,sans-serif;text-align:center';
            b.textContent = #{VIEW_ONLY_MESSAGE.to_json};
            document.body.insertBefore(b, document.body.firstChild);
          });
        })();</script>
      HTML
    end

    MODULES = { open: Open, create: Create, client: Client, read: Read, write: Write }.freeze

    # inferno_core logs the first 100 characters of every request and response body at
    # INFO. Those bodies carry test inputs (a POST /test_runs) and session data, so a
    # credential could reach Loki. Method, path, status and timing are still logged.
    module BodylessRequestLogging
      def log_request(env)
        logger.info("#{env['REQUEST_METHOD']} #{env['rack.url_scheme']}://#{env['HTTP_HOST']}#{env['REQUEST_URI']}")
      end

      def log_response(response, start_time, end_time, exception = nil)
        status, = response
        elapsed = end_time - start_time
        logger.info("#{status} in #{elapsed.in_milliseconds} ms")
      end
    end
  end
end
