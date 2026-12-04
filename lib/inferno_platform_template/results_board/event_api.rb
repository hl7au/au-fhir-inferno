# Event-mode routes, dispatched from Middleware for /board/api/events and the event FHIR
# reads (/board/fhir/Bundle/:id, /board/fhir/DocumentReference/:id).
#
#   GET    /board/api/events                              events and their state
#   GET    /board/api/events/:event                       public config, state and rules
#   POST   /board/api/events/:event/teams                 register a team (token shown once)
#   GET    /board/api/events/:event/team                  the bearer's own team and attempts
#   POST   /board/api/events/:event/team                  {listed}: change listing
#   POST   /board/api/events/:event/submissions           score a session (bearer)
#   GET    /board/api/events/:event/leaderboard           ranked listed teams
#   GET    /board/api/events/:event/exchange              shared documents
#   GET    /board/api/events/:event/reports[?document=]   exchange reports
#   POST   /board/api/events/:event/reports               report on a document (bearer)
#   GET    /board/api/events/:event/reports/:id           one report
#   DELETE /board/api/events/:event/reports/:id           delete your own report (bearer)
#   DELETE /board/api/events/:event/documents/:id         unshare your own document (bearer)
#   GET    /board/api/events/:event/reports/:id/screenshot
#   GET    /board/fhir/Bundle/:id                         a shared document (bearer of a team in the event)
#   GET    /board/fhir/DocumentReference/:id              a report as FHIR
#
# Writes keep stage 1's posture: same-origin Origin, JSON, a body cap, Redis limits and the
# board:disabled kill switch, failing closed, never logging a body, token or session ID.
# The one exception is the submission route (see submission_origin_ok?). Every write runs
# the cheap checks first and reads its body last (see write).
require 'json'
require 'rack/utils'
require 'redis-client'
require 'sequel'
require_relative '../feedback_reference'

module InfernoPlatformTemplate
  module ResultsBoard
    class EventApi
      EVENT_ID = /\A[a-z0-9-]{1,64}\z/
      PUBLIC_ID = Middleware::PUBLIC_ID
      TOKEN = /\ABearer ([A-Za-z0-9_-]{43})\z/
      MAX_BODY_BYTES = Middleware::MAX_BODY_BYTES
      # A report carries a screenshot: 1.5 MB as base64 plus the note and some JSON.
      MAX_REPORT_BYTES = Screenshot::MAX_ENCODED + 8192
      MAX_NOTE = 1000
      JSON_HEADERS = Middleware::JSON_HEADERS
      FHIR_HEADERS = Middleware::FHIR_HEADERS

      TEAM_CONSENTS = {
        'notCertification' => 'Confirm that you understand an event score is a connectathon game result, not ' \
                              'certification or endorsement.',
        'testDataOnly' => 'Confirm that your system holds only synthetic or test data for this event.'
      }.freeze
      REPORT_CONSENT = 'Confirm that your note and screenshot will be public on this event\'s pages.'.freeze
      ARCHIVED = 'This event is archived and read-only.'.freeze
      NOT_OWNER = 'Only the owner of this test session can submit it.'.freeze
      NO_TOKEN = 'Send your team token as Authorization: Bearer <token>.'.freeze
      PAUSED = 'Event submissions are paused just now. Please try again later.'.freeze

      def initialize(store:, limiter:, clock:, events: nil, evidence: nil, public_origin: nil)
        @public_origin = public_origin
        @store = store
        @limiter = limiter
        @clock = clock
        @events = events
        @evidence = evidence || EventEvidence.new
      end

      def call(request, path)
        get = request.get? || request.head?
        case path
        when '/board/api/events' then get ? list(request) : method_not_allowed
        when %r{\A/board/api/events/([^/]+)(/.*)?\z}
          event = find_event(Regexp.last_match(1))
          return json(404, error: 'No such event.') if event.nil?

          @store.practice_reset_if_due(event, now: now)
          event_route(request, event, Regexp.last_match(2).to_s, get)
        when %r{\A/board/fhir/Bundle/([^/]+)\z} then get ? bundle(request, Regexp.last_match(1)) : method_not_allowed
        when %r{\A/board/fhir/DocumentReference/([^/]+)\z}
          get ? document_reference(request, Regexp.last_match(1)) : method_not_allowed
        else json(404, error: 'Not found')
        end
      end

      private

      def events
        @events || EventConfig.events
      end

      def find_event(id)
        id.match?(EVENT_ID) ? events[id] : nil
      end

      def now
        @clock.call
      end

      def event_route(request, event, sub, get)
        case sub
        when '', '/' then get ? json(200, Presenter.event(event, base(request), now)) : method_not_allowed
        when '/teams'
          return method_not_allowed unless request.post?

          write(request, event, kind: :register, team: false, open: :registration) { |data, _| register(request, event, data) }
        when '/team'
          return own_team(request, event) if get
          return write(request, event, kind: :team) { |data, team| set_listing(team, data) } if request.post?

          method_not_allowed
        when '/submissions'
          return method_not_allowed unless request.post?

          write(request, event, kind: :submit, open: :attempts, bearer_without_origin: true) do |data, team|
            submit(request, event, data, team)
          end
        when '/leaderboard' then get ? leaderboard(request, event) : method_not_allowed
        when '/exchange' then get ? exchange(request, event) : method_not_allowed
        when '/reports'
          return reports(request, event) if get
          if request.post?
            return write(request, event, kind: :report, max: MAX_REPORT_BYTES, open: :attempts) do |data, team|
              create_report(request, event, data, team)
            end
          end

          method_not_allowed
        when %r{\A/reports/([^/]+)\z}
          id = Regexp.last_match(1)
          return report(request, event, id) if get
          return delete_report(request, event, id) if request.delete?

          method_not_allowed
        when %r{\A/reports/([^/]+)/screenshot\z} then get ? screenshot(event, Regexp.last_match(1)) : method_not_allowed
        when %r{\A/documents/([^/]+)\z} then request.delete? ? unshare(request, event, Regexp.last_match(1)) : method_not_allowed
        else json(404, error: 'Not found')
        end
      end

      # ---- reads ----

      def list(request)
        rows = events.values.sort_by(&:starts_at).map do |event|
          { id: event.id, name: event.name, state: event.state(now), practice: event.practice?(now),
            startsAt: Presenter.iso(event.starts_at), endsAt: Presenter.iso(event.ends_at),
            url: Presenter.event_url(base(request), event.id) }
        end
        json(200, events: rows, game: EVENT_GAME, notice: NOTICE)
      end

      def practice_board?(event)
        event.practice?(now)
      end

      def leaderboard(request, event)
        standings = @store.standings(event.id, practice: practice_board?(event))
        json(200, Presenter.leaderboard(event, standings, base(request), now))
      end

      def exchange(request, event)
        practice = practice_board?(event)
        counts = @store.report_counts(event.id, practice: practice)
        documents = @store.shared_documents(event.id, practice: practice).map do |row|
          Presenter.document(row, base(request), report_count: counts.fetch(row[:id], 0))
        end
        json(200, event: { id: event.id, name: event.name, state: event.state(now), interop: event.interop },
                  exchangeNote: EXCHANGE_UNSCORED, notice: NOTICE, documents: documents,
                  access: 'Reading a shared document needs the token of a team registered in this event.')
      end

      def reports(request, event)
        document_id = request.GET['document']
        rows =
          if document_id.nil?
            @store.event_reports(event.id, practice: practice_board?(event))
          else
            document = document_in(event, document_id)
            return json(404, error: 'No such shared document in this event.') if document.nil?

            @store.document_reports(document[:id])
          end
        json(200, reports: rows.map { |row| Presenter.report(row, base(request)) },
                  publicNote: 'Report notes and screenshots are public on this event\'s pages.',
                  exchangeNote: EXCHANGE_UNSCORED)
      end

      def report(request, event, id)
        row = report_in(event, id)
        return json(404, error: 'No such report.') if row.nil?

        json(200, Presenter.report(row, base(request)))
      end

      def screenshot(event, id)
        row = id.match?(PUBLIC_ID) ? @store.screenshot(id) : nil
        return json(404, error: 'No such screenshot.') if row.nil? || row[:event_id] != event.id
        return json(404, error: 'No such screenshot.') unless Screenshot::TYPES.key?(row[:screenshot_type])

        [200, Screenshot.headers(row[:screenshot_type]), [row[:screenshot].to_s.b]]
      end

      def own_team(request, event)
        token = bearer(request)
        return json(401, error: NO_TOKEN) if token.nil?

        team = @store.authenticate_team(event.id, token)
        shared = @store.team_shared_document(team[:id])
        json(200, team: Presenter.team_private(team),
                  document: shared && { id: shared[:public_id], sharedAt: Presenter.iso(shared[:shared_at]) },
                  attempts: @store.team_attempts(team[:id]).map { |row| Presenter.attempt(row) },
                  standing: standing_for(event, team, practice_board?(event)))
      rescue Store::Forbidden => e
        json(403, error: e.message)
      end

      # A shared document. Registration-gated: only a team in the same event, presenting its
      # token, while the event is not archived (the archive carries its own copy).
      def bundle(request, id)
        document = id.match?(PUBLIC_ID) ? @store.find_document(id, content: true) : nil
        return fhir(404, FhirMapper.operation_outcome('not-found', 'No such shared document.')) if document.nil?

        event = events[document[:event_id]]
        if event.nil? || event.archived
          return fhir(403, FhirMapper.operation_outcome('forbidden', 'This event is archived; read its archive instead.'))
        end

        token = bearer(request)
        return fhir(401, FhirMapper.operation_outcome('login', NO_TOKEN)) if token.nil?

        @store.authenticate_team(event.id, token)
        unless document[:status] == 'shared'
          why = document[:status] == 'superseded' ? 'replaced by a later share from its team' : 'unshared by its team'
          return fhir(410, FhirMapper.operation_outcome('deleted', "This document was #{why}; its content is deleted."))
        end

        [200, FHIR_HEADERS.dup, [document[:content_json]]]
      rescue Store::Forbidden => e
        fhir(403, FhirMapper.operation_outcome('forbidden', e.message))
      end

      def document_reference(request, id)
        row = id.match?(PUBLIC_ID) ? @store.find_report(id) : nil
        return fhir(404, FhirMapper.operation_outcome('not-found', 'No such report.')) if row.nil?

        fhir(200, FhirMapper.document_reference(row, base(request)))
      end

      # ---- writes ----

      def register(request, event, data)
        listed = data['listed']
        raise Declaration::Invalid, 'Choose whether your team is listed on the public event board.' unless [true, false].include?(listed)

        consent!(data['consent'], TEAM_CONSENTS)
        organisation = Declaration.name(data['organisation'], 'organisation name', nil)
        product = Declaration.name(data['product'], 'product name', nil)
        raise Declaration::Invalid, 'Enter your organisation name.' if organisation.length < 2
        raise Declaration::Invalid, 'Enter your product name.' if product.empty?

        if event.code_required
          expected = event.registration_code
          return json(403, error: 'Registration is not open: no registration code is configured.') if expected.nil?

          given = data['registrationCode']
          unless given.is_a?(String) && Rack::Utils.secure_compare(Store.token_digest(given), Store.token_digest(expected))
            return json(403, error: 'The registration code is not right.')
          end
        end

        team, token = @store.create_team(event_id: event.id, organisation: organisation, product: product, listed: listed)
        json(201, team: Presenter.team_private(team), teamToken: token,
                  tokenNote: 'This team token is shown once and cannot be recovered. You need it to submit, to read ' \
                             'shared documents, to report and to change your listing.',
                  eventUrl: Presenter.event_url(base(request), event.id), game: EVENT_GAME, notice: NOTICE)
      end

      def set_listing(team, data)
        listed = data['listed']
        raise Declaration::Invalid, 'Send listed: true or false.' unless [true, false].include?(listed)

        json(200, team: Presenter.team_private(@store.set_team_listed(team[:id], listed)))
      end

      def submit(request, event, data, team)
        session_id = Declaration.session_id(data['sessionId'])
        share = data.fetch('shareDocument', false)
        raise Declaration::Invalid, 'shareDocument must be true or false.' unless [true, false].include?(share)
        if share && data['syntheticDataOnly'] != true
          raise Declaration::Invalid, 'To share your document, confirm that it contains synthetic data only.'
        end
        return json(403, error: NOT_OWNER) unless SessionOwnership.owner?(request, session_id)

        evidence = @evidence.from_session(session_id, event)
        result = EventScoring.score(evidence.facts, event.points)
        submitted_at = now
        practice = event.practice_time?(submitted_at)
        shared = nil
        content, note = share ? shareable(event, result, session_id) : [nil, nil]

        attempt = @store.db.transaction do
          row = @store.record_attempt(event_id: event.id, team_id: team[:id], practice: practice, result: result,
                                      summary: evidence.summary, session_reference: FeedbackReference.for(session_id),
                                      submitted_at: submitted_at)
          if content
            sections = EventScoring.sections_breakdown(JSON.parse(content), event.points, EventScoring.section_names)
            shared = @store.share_document(event_id: event.id, team_id: team[:id], attempt_id: row[:id],
                                           practice: practice, content_json: content, sections: sections,
                                           shared_at: submitted_at)
          end
          row
        end

        json(201, attempt: Presenter.attempt(attempt),
                  standing: standing_for(event, team, practice),
                  document: { requested: share, shared: !shared.nil?, id: shared&.[](:public_id), note: note,
                              exchangeUrl: shared && Presenter.event_url(base(request), event.id, 'exchange') },
                  game: EVENT_GAME, notice: NOTICE)
      end

      # [content_json or nil, note]. Never raises: a document that cannot be shared still
      # leaves a scored attempt.
      def shareable(event, result, session_id)
        return [nil, 'The interop exchange is off for this event.'] unless event.interop

        fact = result['scoredFacts']
        [EventDocument.prepare_for_share(fact&.document, session_id, origin: fact&.endpoint_origin), nil]
      rescue EventDocument::Refused => e
        [nil, e.message]
      end

      def standing_for(event, team, practice)
        standings = @store.standings(event.id, practice: practice)
        mine = standings.find { |row| row[:team][:id] == team[:id] }
        return nil if mine.nil?

        listed_rank = team[:listed] && mine[:rank] ? standings.select { |row| row[:team][:listed] && row[:rank] }.index(mine)&.+(1) : nil
        { listed: team[:listed] ? true : false, rank: listed_rank, score: mine[:best]&.[](:score),
          reachedAt: mine[:best] ? Presenter.iso(mine[:best][:submitted_at]) : nil, attempts: mine[:attempt_count],
          board: practice ? 'practice' : 'event' }
      end

      def create_report(request, event, data, team)
        document_id = data['documentId']
        raise Declaration::Invalid, 'Choose the shared document you loaded.' unless document_id.is_a?(String) && document_id.match?(PUBLIC_ID)

        outcome = data['outcome']
        unless Store::REPORT_OUTCOMES.include?(outcome)
          raise Declaration::Invalid, "Choose an outcome: #{Store::REPORT_OUTCOMES.join(', ')}."
        end
        raise Declaration::Invalid, REPORT_CONSENT unless data.dig('consent', 'publicReport') == true

        note = Declaration.note(data['note'], MAX_NOTE)
        document = document_in(event, document_id)
        return json(404, error: 'No such shared document in this event.') if document.nil? || document[:status] != 'shared'
        return json(422, error: 'Report on another team\'s document, not your own.') if document[:team_id] == team[:id]

        image, type = data['screenshot'].nil? || data['screenshot'] == '' ? [nil, nil] : Screenshot.decode!(data['screenshot'])
        row = @store.create_report(event_id: event.id, document_id: document[:id], team_id: team[:id],
                                   practice: event.practice_time?(now), outcome: outcome, note: note,
                                   screenshot: image, screenshot_type: type,
                                   storage_limit: event.screenshot_storage_bytes)
        json(201, report: Presenter.report(row, base(request)))
      rescue Store::StorageFull => e
        json(507, error: e.message)
      end

      def delete_report(request, event, id)
        return json(403, error: 'Delete reports from the exchange page on this Inferno site.') unless same_origin?(request)
        return json(404, error: 'No such report.') unless id.match?(PUBLIC_ID)

        token = bearer(request)
        return json(401, error: NO_TOKEN) if token.nil?
        return json(409, error: ARCHIVED) if event.archived

        team = @store.authenticate_team(event.id, token)
        limited = limit(@limiter.admit_withdraw(request.ip))
        return limited if limited

        @store.delete_report(id, team[:id])
        json(200, id: id, deleted: true)
      rescue Store::NotFound => e
        json(404, error: e.message)
      rescue Store::Forbidden => e
        json(403, error: e.message)
      rescue RedisClient::Error
        json(503, error: Middleware::UNAVAILABLE)
      end

      # A team unshares its own document: the content is deleted and the row kept as a
      # tombstone, so reports on it still say it was withdrawn.
      def unshare(request, event, id)
        return json(403, error: 'Unshare documents from the exchange page on this Inferno site.') unless same_origin?(request)
        return json(404, error: 'No such document.') unless id.match?(PUBLIC_ID)

        token = bearer(request)
        return json(401, error: NO_TOKEN) if token.nil?
        return json(409, error: ARCHIVED) if event.archived

        team = @store.authenticate_team(event.id, token)
        limited = limit(@limiter.admit_withdraw(request.ip))
        return limited if limited

        row = @store.unshare_document(id, team[:id])
        json(200, id: row[:public_id], status: row[:status])
      rescue Store::NotFound => e
        json(404, error: e.message)
      rescue Store::Forbidden => e
        json(403, error: e.message)
      rescue RedisClient::Error
        json(503, error: Middleware::UNAVAILABLE)
      end

      # ---- helpers ----

      def document_in(event, public_id)
        return nil unless public_id.is_a?(String) && public_id.match?(PUBLIC_ID)

        document = @store.find_document(public_id)
        document && document[:event_id] == event.id ? document : nil
      end

      def report_in(event, public_id)
        return nil unless public_id.match?(PUBLIC_ID)

        row = @store.find_report(public_id)
        row && row[:event_id] == event.id ? row : nil
      end

      def consent!(value, consents)
        consent = value.is_a?(Hash) ? value : {}
        consents.each { |key, message| raise Declaration::Invalid, message unless consent[key] == true }
      end

      def bearer(request)
        request.get_header('HTTP_AUTHORIZATION').to_s[TOKEN, 1]
      end

      # Every event write needs a same-origin Origin header, except a submission that
      # carries a bearer token and no Origin at all. Why the exception is safe: the point of
      # the Origin check is cross-site request forgery, which rides on credentials a browser
      # attaches by itself (cookies). A bearer token is never attached by a browser; a page on
      # another site can only send it if it already knows it, and any browser request it
      # makes carries that site's Origin, which is refused here. A CI job calling the API
      # with curl sends no Origin and does send the token, so submissions stay scriptable.
      # The session owner check (SessionOwnership) still applies in full.
      def submission_origin_ok?(request)
        request.get_header('HTTP_ORIGIN').nil? && !bearer(request).nil?
      end

      def same_origin?(request)
        Origin.same_origin?(request, @public_origin)
      end

      def base(request)
        Origin.public_base(request, @public_origin)
      end

      # Every event write, cheapest check first, so a request that will be refused costs
      # nothing to refuse: origin, content type, Content-Length against the cap (before a
      # byte is read), the event's own state, the kill switch, then the team token (looked
      # up by digest), then the limiter, and only then is the body read, parsed and handed
      # over (with the team) to be validated and decoded. Token before limiter, so requests
      # without a valid token cannot use up the room's or everyone's limit.
      #   kind  the limiter bucket; team  false for registration (no token yet)
      #   open  :registration or :attempts, the event state the write needs
      def write(request, event, kind:, max: MAX_BODY_BYTES, team: true, open: nil, bearer_without_origin: false)
        unless same_origin?(request) || (bearer_without_origin && submission_origin_ok?(request))
          return json(403, error: 'Use the event pages on this Inferno site, or send your team token as a bearer token.')
        end
        return json(415, error: 'Expected JSON') unless request.media_type == 'application/json'

        length = request.content_length.to_s
        return json(411, error: 'Send the request with a Content-Length header.') unless length.match?(/\A\d{1,12}\z/)
        return json(413, error: 'The request is too long.') if length.to_i > max
        return json(409, error: ARCHIVED) if event.archived

        closed = closed_response(event, open)
        return closed if closed
        return json(503, error: PAUSED) if @limiter.disabled?

        row = nil
        if team
          token = bearer(request)
          return json(401, error: NO_TOKEN) if token.nil?

          row = @store.authenticate_team(event.id, token)
        end
        limited = limit(@limiter.admit_event(kind, request.ip))
        return limited if limited

        raw = String.new(request.body&.read(max + 1).to_s, encoding: Encoding::UTF_8)
        return json(413, error: 'The request is too long.') if raw.bytesize > max
        return json(422, error: 'The request could not be read.') unless raw.valid_encoding?

        data = JSON.parse(raw)
        return json(422, error: 'The request could not be read.') unless data.is_a?(Hash)

        yield data, row
      rescue JSON::ParserError
        json(422, error: 'The request could not be read.')
      rescue Declaration::Invalid, SummaryBuilder::NotPublishable, Screenshot::Invalid => e
        json(422, error: e.message)
      rescue Store::Forbidden => e
        json(403, error: e.message)
      rescue Store::NameTaken => e
        json(409, error: e.message)
      rescue RedisClient::Error
        json(503, error: Middleware::UNAVAILABLE)
      rescue Sequel::UniqueConstraintViolation
        json(409, error: 'Another change happened at the same moment. Please try again.')
      end

      def closed_response(event, open)
        case open
        when :registration
          json(409, error: 'Registration for this event has closed.') unless event.open_for_registration?(now)
        when :attempts
          unless event.open_for_attempts?(now)
            json(409, error: "Submissions and reports are closed: the event is #{event.state(now)}. Practice runs until " \
                             'practice ends; the event accepts submissions between its start and end.')
          end
        end
      end

      def limit(decision)
        case decision
        when :disabled then json(503, error: PAUSED)
        when :source_limited, :global_limited then json(429, error: Middleware::TOO_MANY)
        end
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
