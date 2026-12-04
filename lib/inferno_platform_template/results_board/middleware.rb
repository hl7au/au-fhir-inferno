# The board's routes, all under /board/. The pages themselves (/board/, /board/suite/,
# /board/entry/, /board/publish/) are Jekyll pages served by StaticSite below; this
# middleware owns only /board/api/, /board/fhir/ and /board/badges/, and passes every
# other request through untouched. With RESULTS_BOARD_ENABLED unset it passes everything
# through, its own paths included, so the pages see no config endpoint and show their
# "not enabled here" state.
#
# Writes (preview, publish, withdraw) follow the feedback intake's posture: same-origin
# Origin header, JSON only, a body cap, Redis limits and the board:disabled kill switch,
# failing closed, and never logging a body or a session ID. Reads are public GETs with
# caching disabled, except the badge, which caches for five minutes and sets no cookie.
require 'cgi'
require 'json'
require 'redis-client'
require 'sequel'
require_relative '../feedback_reference'

module InfernoPlatformTemplate
  module ResultsBoard
    class Middleware
      PREFIXES = ['/board/api/', '/board/fhir/', '/board/badges/'].freeze
      MAX_BODY_BYTES = 4096
      PUBLIC_ID = /\A[A-Za-z0-9]{22}\z/
      SUITE_ID = /\A[a-z0-9_]{1,100}\z/
      JSON_HEADERS = { 'Content-Type' => 'application/json', 'Cache-Control' => 'no-store',
                       'X-Content-Type-Options' => 'nosniff' }.freeze
      FHIR_HEADERS = JSON_HEADERS.merge('Content-Type' => 'application/fhir+json').freeze
      BADGE_HEADERS = { 'Content-Type' => 'image/svg+xml; charset=utf-8', 'Cache-Control' => 'public, max-age=300',
                        'X-Content-Type-Options' => 'nosniff',
                        'Content-Security-Policy' => "default-src 'none'; style-src 'unsafe-inline'" }.freeze

      TOO_MANY = 'Too many requests just now. Please try again later.'.freeze
      PAUSED = 'Publishing to the results board is paused just now. Please try again later.'.freeze
      UNAVAILABLE = 'The results board is temporarily unavailable. Please try again later.'.freeze
      NOT_OWNER = 'Only the owner of this test session can publish its result.'.freeze

      # events: a Hash of event id => EventConfig::Event (default: the event files).
      # public_origin: the configured origin absolute URLs are built from (Origin.configured,
      # INFERNO_HOST); nil builds them from the request (see origin.rb).
      def initialize(app, enabled: ResultsBoard.enabled?, store: nil, limiter: nil, builder: nil, clock: -> { Time.now },
                     events: nil, public_origin: Origin.configured)
        @app = app
        @public_origin = public_origin
        @enabled = enabled
        @store = store
        @limiter = limiter
        @builder = builder || SummaryBuilder.new
        @clock = clock
        @events = events
      end

      def call(env)
        return @app.call(env) unless @enabled

        path = env['PATH_INFO'].to_s
        return @app.call(env) unless PREFIXES.any? { |prefix| path.start_with?(prefix) }

        request = Rack::Request.new(env)
        response = handle(request, path)
        request.head? ? [response[0], response[1], []] : response
      end

      private

      # Only the board's own requests reach this rescue; everything else passed through
      # call to the next app untouched.
      def handle(request, path)
        route(request, path)
      rescue StandardError => e
        # Fail closed. Log the class only: messages can quote a request body.
        warn "Results board request failed: #{e.class}"
        json(500, error: UNAVAILABLE)
      end

      def store
        @store ||= Store.new
      end

      def limiter
        @limiter ||= Limiter.new
      end

      def event_api
        @event_api ||= EventApi.new(store: store, limiter: limiter, clock: @clock, events: @events,
                                    evidence: EventEvidence.new(builder: @builder), public_origin: @public_origin)
      end

      def route(request, path)
        get = request.get? || request.head?
        case path
        when %r{\A/board/api/events(?:/|\z)}, %r{\A/board/fhir/(?:Bundle|DocumentReference)/}
          event_api.call(request, path)
        when '/board/api/config' then get ? config : method_not_allowed
        when '/board/api/preview' then request.post? ? write(request) { |data| preview(request, data) } : method_not_allowed
        when '/board/api/entries' then request.post? ? write(request) { |data| publish(request, data) } : method_not_allowed
        when %r{\A/board/api/entries/([^/]+)\z}
          id = Regexp.last_match(1)
          return entry(request, id) if get
          return withdraw(request, id) if request.delete?

          method_not_allowed
        when %r{\A/board/api/entries/([^/]+)/summary\z} then get ? summary(Regexp.last_match(1)) : method_not_allowed
        when '/board/api/boards' then get ? boards(request) : method_not_allowed
        when %r{\A/board/api/boards/([^/]+)\z} then get ? board(request, Regexp.last_match(1)) : method_not_allowed
        when '/board/fhir/metadata' then get ? fhir(200, FhirMapper.capability_statement(base(request), @clock.call)) : method_not_allowed
        when '/board/fhir/TestReport' then get ? test_report_search(request) : method_not_allowed
        when %r{\A/board/fhir/TestReport/([^/]+)\z} then get ? test_report(request, Regexp.last_match(1)) : method_not_allowed
        when %r{\A/board/badges/([^/]+)\.svg\z} then get ? badge(Regexp.last_match(1)) : method_not_allowed
        else json(404, error: 'Not found')
        end
      end

      # ---- reads ----

      def config
        json(200, enabled: true, paused: paused?, notice: NOTICE, notRanked: NOT_RANKED)
      end

      # Paused while the kill switch is set, and also when Redis cannot say.
      def paused?
        limiter.disabled?
      rescue RedisClient::Error
        true
      end

      # A withdrawn entry answers with its id, status and date only (Presenter.withdrawn).
      # A superseded one keeps its content: its publisher replaced it rather than withdrew it.
      def entry(request, id)
        row = id.match?(PUBLIC_ID) ? store.find_entry(id) : nil
        return json(404, error: 'No such entry.') if row.nil?
        return json(200, Presenter.withdrawn(row)) if Presenter.withdrawn?(row)

        json(200, Presenter.entry(row, base(request), @clock.call))
      end

      # The stored summary document byte for byte, so SHA-256 of this body is the
      # entry's evidence digest. Gone once withdrawn.
      def summary(id)
        row = id.match?(PUBLIC_ID) ? store.find_entry(id) : nil
        return json(404, error: 'No such entry.') if row.nil?
        return json(410, Presenter.withdrawn(row)) if Presenter.withdrawn?(row)

        [200, JSON_HEADERS.dup, [row[:summary_json]]]
      end

      def boards(request)
        now = @clock.call
        rows = store.boards(now: now).map do |board|
          {
            suiteId: board[:suite_id], suiteTitle: board[:suite_title], igShortName: board[:ig_short_name],
            igPackage: board[:ig_package], igVersion: board[:ig_version], entryCount: board[:entry_count],
            fullSuiteCount: board[:full_suite_count],
            url: "#{base(request)}/board/suite/?id=#{board[:suite_id]}"
          }
        end
        json(200, boards: rows, notice: NOTICE)
      end

      def board(request, suite_id)
        return json(404, error: 'No such board.') unless suite_id.match?(SUITE_ID)

        now = @clock.call
        rows = store.live_entries(suite_id: suite_id, now: now)
        first = rows.first
        json(200,
             suite: first && { id: suite_id, title: first[:suite_title], igShortName: first[:ig_short_name],
                               igPackage: first[:ig_package], igVersion: first[:ig_version] },
             suiteId: suite_id,
             order: 'alphabetical by organisation, then product',
             notRanked: NOT_RANKED, notice: NOTICE,
             entries: rows.map { |row| Presenter.board_row(row, base(request), now) })
      end

      def test_report(request, id)
        row = id.match?(PUBLIC_ID) ? store.find_entry(id) : nil
        return fhir(404, FhirMapper.operation_outcome('not-found', 'No such TestReport.')) if row.nil?
        return fhir(410, FhirMapper.withdrawn_outcome(row)) if Presenter.withdrawn?(row)

        fhir(200, FhirMapper.test_report(row, base(request), @clock.call))
      end

      def test_report_search(request)
        suite_id = request.GET['testscript'].to_s
        unless suite_id.match?(SUITE_ID)
          return fhir(400, FhirMapper.operation_outcome('required', 'Search by testscript=<Inferno suite ID>.'))
        end

        now = @clock.call
        rows = store.live_entries(suite_id: suite_id, now: now, limit: Store::SEARCH_LIMIT, summaries: true)
        self_url = "#{base(request)}/board/fhir/TestReport?testscript=#{suite_id}"
        fhir(200, FhirMapper.search_bundle(rows, base(request), self_url, now))
      end

      def badge(id)
        row = id.match?(PUBLIC_ID) ? store.find_entry(id) : nil
        [200, BADGE_HEADERS.dup, [Badge.render(row, @clock.call)]]
      end

      # ---- writes ----

      def write(request)
        return json(403, error: 'Open the publish page on this Inferno site to publish a result.') unless same_origin?(request)
        return json(415, error: 'Expected JSON') unless request.media_type == 'application/json'

        length = request.content_length.to_s
        return json(411, error: 'Send the request with a Content-Length header.') unless length.match?(/\A\d{1,12}\z/)
        return json(413, error: 'The request is too long.') if length.to_i > MAX_BODY_BYTES

        raw = String.new(request.body&.read(MAX_BODY_BYTES + 1).to_s, encoding: Encoding::UTF_8)
        return json(413, error: 'The request is too long.') if raw.bytesize > MAX_BODY_BYTES
        return json(422, error: 'The request could not be read.') unless raw.valid_encoding?

        data = JSON.parse(raw)
        return json(422, error: 'The request could not be read.') unless data.is_a?(Hash)

        yield data
      rescue JSON::ParserError
        json(422, error: 'The request could not be read.')
      rescue Declaration::Invalid, SummaryBuilder::NotPublishable => e
        json(422, error: e.message)
      rescue Store::Forbidden => e
        json(403, error: e.message)
      rescue Store::NameTaken => e
        json(409, error: e.message)
      rescue RedisClient::Error
        json(503, error: UNAVAILABLE)
      rescue Sequel::UniqueConstraintViolation
        json(409, error: 'Another publish for this suite happened at the same moment. Please try again.')
      end

      def preview(request, data)
        session_id = Declaration.session_id(data['sessionId'])
        limited = limit(limiter.admit_preview(request.ip))
        return limited if limited
        return json(403, error: NOT_OWNER) unless SessionOwnership.owner?(request, session_id)

        summary = @builder.from_session(session_id)
        json(200, summary: summary, evidenceDigest: SummaryBuilder.digest(summary),
                  tested: "Tested with #{summary.dig('kit', 'name')} #{summary.dig('kit', 'version')} against " \
                          "#{summary.dig('ig', 'shortName')} #{summary.dig('ig', 'version')}",
                  notice: NOTICE)
      end

      def publish(request, data)
        session_id = Declaration.session_id(data['sessionId'])
        Declaration.consent!(data['consent'])
        existing = data.key?('publisherSlug') && !data['publisherSlug'].to_s.empty?
        if existing
          slug = Declaration.slug(data['publisherSlug'])
          token = Declaration.token(data['managementToken'])
          new_version = Declaration.product_version(data.dig('publisher', 'productVersion'), session_id) if data['publisher'].is_a?(Hash)
        else
          declared = Declaration.publisher(data['publisher'], session_id: session_id)
        end

        limited = limit(limiter.admit_publish(request.ip))
        return limited if limited
        return json(403, error: NOT_OWNER) unless SessionOwnership.owner?(request, session_id)

        summary = @builder.from_session(session_id)
        reference = FeedbackReference.for(session_id)
        created_token = nil
        row = store.db.transaction do
          publisher =
            if existing
              store.authenticate_publisher(slug, token).tap do |found|
                store.update_publisher(found[:id], product_version: new_version) if new_version
              end
            else
              created, created_token = store.create_publisher(**declared)
              created
            end
          store.publish(publisher_id: publisher[:id], summary: summary, session_reference: reference)
        end

        base = base(request)
        body = {
          id: row[:public_id], url: Presenter.entry_url(base, row[:public_id]),
          badgeUrl: Presenter.badge_url(base, row[:public_id]),
          publisherSlug: row[:publisher][:slug],
          snippets: snippets(row, base),
          entry: Presenter.entry(row, base, @clock.call)
        }
        body[:managementToken] = created_token if created_token
        json(201, body)
      end

      def withdraw(request, id)
        return json(403, error: 'Withdraw entries from the entry page on this Inferno site.') unless same_origin?(request)
        return json(404, error: 'No such entry.') unless id.match?(PUBLIC_ID)

        token = request.get_header('HTTP_AUTHORIZATION').to_s[/\ABearer ([A-Za-z0-9_-]{43})\z/, 1]
        return json(401, error: 'Enter the management token you saved when you first published.') if token.nil?

        limited = limit(limiter.admit_withdraw(request.ip))
        return limited if limited

        row = store.withdraw(id, token)
        json(200, id: row[:public_id], status: row[:status], statusChangedAt: Presenter.iso(row[:status_changed_at]))
      rescue Store::NotFound
        json(404, error: 'No such entry.')
      rescue Store::Forbidden => e
        json(403, error: e.message)
      rescue RedisClient::Error
        json(503, error: UNAVAILABLE)
      end

      def limit(decision)
        case decision
        when :disabled then json(503, error: PAUSED)
        when :source_limited, :global_limited then json(429, error: TOO_MANY)
        end
      end

      def snippets(row, base)
        entry = Presenter.entry_url(base, row[:public_id])
        badge = Presenter.badge_url(base, row[:public_id])
        alt = "#{Presenter.tested_line(row)} (AU Inferno results board entry)"
        {
          html: %(<a href="#{CGI.escapeHTML(entry)}"><img src="#{CGI.escapeHTML(badge)}" alt="#{CGI.escapeHTML(alt)}"></a>),
          markdown: "[![#{alt.gsub(/[\[\]]/, '')}](#{badge})](#{entry})"
        }
      end

      def same_origin?(request)
        Origin.same_origin?(request, @public_origin)
      end

      def base(request)
        Origin.public_base(request, @public_origin)
      end

      def method_not_allowed
        json(405, error: 'Method not allowed')
      end

      def json(status, object)
        [status, JSON_HEADERS.dup, [JSON.generate(object)]]
      end

      def fhir(status, object)
        [status, FHIR_HEADERS.dup, [JSON.generate(object)]]
      end
    end
  end
end
