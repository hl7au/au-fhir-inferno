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
        test_session_id.present? &&
          !Inferno::Repositories::TestSessions::Model.where(id: test_session_id.to_s).empty?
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
        add_owner_key_to_json(res, key) if res.status == 200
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
        return super unless session_exists?(session_id)

        level = SessionAccess.level(req.env, session_id)
        unless SessionAccess.write_allowed?(level)
          res.format = :json
          halt 403, FORBIDDEN_BODY
        end

        reconcile_redacted_inputs(req, session_id, level) if self.class.name.end_with?('TestRuns::Create')
        super
      end

      # A client that loaded redacted values can send "[REDACTED]" back. An owner keeps
      # the stored secret. In a legacy session, where anyone with the ID may run, stored
      # secrets are never reused: the run gets only what this request supplies.
      def reconcile_redacted_inputs(req, session_id, level)
        inputs = req.params[:inputs]
        return unless inputs.is_a?(Array)

        stored = Inferno::Repositories::SessionData::Model.where(test_session_id: session_id.to_s)
          .select_hash(:name, :value)

        inputs.reject! do |input|
          next false unless SessionRedaction.marker?(input[:value])

          name = input[:name].to_s.downcase
          level == :owner ? restore_marked(input, stored[name]) : strip_marked(input)
        end

        clear_unsupplied_secrets(session_id, inputs) if level == :legacy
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

      def clear_unsupplied_secrets(session_id, inputs)
        redaction = SessionRedaction.new(input_types: SessionRedaction.input_types_for(session_id))
        supplied = inputs.map { |input| input[:name].to_s.downcase }
        rows = Inferno::Repositories::SessionData::Model.where(test_session_id: session_id.to_s)
        names = rows.select_map(:name).reject { |name| supplied.include?(name) }.select do |name|
          redaction.secret_name?(name)
        end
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
        super
        return unless session_exists?(session_id)
        return if SessionAccess.level(req.env, session_id) == :owner
        return unless res.status == 200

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

        session_id = req.params[:id]
        return unless session_exists?(session_id)
        return unless SessionAccess.level(req.env, session_id) == :viewer

        body = res.body.join
        res.body = body.sub('<head>', "<head>#{VIEW_ONLY_SCRIPT}")
      end

      # The web client decides read-only mode from "/view" in the URL fragment, which the
      # server never sees. A viewer's page gets it added before the client starts, so the
      # viewer sees the read-only UI rather than run buttons the server will refuse.
      VIEW_ONLY_SCRIPT = <<~HTML.gsub(/\n\s*/, '').freeze
        <script>(function(){
          var parts = location.hash.replace(/^#/, '').split('/').filter(Boolean);
          if (parts.indexOf('view') !== -1) return;
          var suite = location.pathname.split('/').filter(Boolean).slice(-2)[0];
          if (parts.length === 0) parts.push(suite);
          history.replaceState(null, '', location.pathname + location.search + '#' + parts.join('/') + '/view');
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
        logger.info("#{exception.class}: #{exception.message}") if exception
      end
    end
  end
end
