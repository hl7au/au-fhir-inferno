# Store's event-mode methods: teams, attempts, shared documents, reports and the practice
# reset. Kept in its own file for length; it is the same Store class, and still the only
# code that reads or writes board_ tables.
require 'rack/utils'
require 'securerandom'
require_relative 'store'

module InfernoPlatformTemplate
  module ResultsBoard
    class Store
      class PracticeOver < StandardError; end
      class Closed < StandardError; end
      # The event's screenshot storage (EventConfig screenshot_storage_mb) is used up.
      class StorageFull < StandardError; end

      STORAGE_FULL = 'This event\'s screenshot storage is full, so the screenshot was not stored. Send the report ' \
                     'without a screenshot, or ask the event organisers.'.freeze

      REPORT_OUTCOMES = %w[loaded loaded_with_issues failed_to_load].freeze
      TEAM_NAME_TAKEN = 'A team with these organisation and product names is already registered in this event. If it ' \
                        'is yours, use the team token you were given at registration; otherwise choose different ' \
                        'names.'.freeze

      def event_states = db[Schema::EVENT_STATES]
      def teams = db[Schema::TEAMS]
      def attempts = db[Schema::ATTEMPTS]
      def documents = db[Schema::DOCUMENTS]
      def reports = db[Schema::REPORTS]

      def self.public_id
        SecureRandom.alphanumeric(22)
      end

      # ---- teams ----

      # Creates a publisher and its team in the event. Returns [team_row, token]; the token
      # is shown once.
      def create_team(event_id:, organisation:, product:, listed:, synthetic: false, token: self.class.new_token,
                      registered_at: @clock.call)
        db.transaction do
          publisher, = create_publisher(organisation: organisation, product: product, synthetic: synthetic, token: token,
                                        name_scope: "event:#{event_id}", taken_message: TEAM_NAME_TAKEN)
          id = teams.insert(public_id: self.class.public_id, event_id: event_id, publisher_id: publisher[:id],
                            token_digest: self.class.token_digest(token), listed: listed,
                            registered_at: local(registered_at))
          [find_team(id), token]
        end
      end

      # The team row merged with its publisher's names, or nil.
      def find_team(id)
        row = teams.where(id: id).first
        row && with_publisher(row)
      end

      # The team in this event holding this token. Lookup is by the token's digest, which
      # is unique, then compared in constant time.
      def authenticate_team(event_id, token)
        digest = self.class.token_digest(token)
        row = teams.where(token_digest: digest, event_id: event_id.to_s).first
        unless row && Rack::Utils.secure_compare(row[:token_digest], digest)
          raise Forbidden, 'That team token is not registered for this event.'
        end

        with_publisher(row)
      end

      def set_team_listed(team_id, listed)
        teams.where(id: team_id).update(listed: listed)
        find_team(team_id)
      end

      # Every team in an event, oldest first, with its publisher's public names. One small
      # row per team (standings rank over all of them; the leaderboard shows LIST_LIMIT).
      def event_teams(event_id)
        rows = teams.where(event_id: event_id.to_s).select(:id, :public_id, :event_id, :publisher_id, :listed, :registered_at)
                    .order(:id).all
        publisher_rows = publishers.where(id: rows.map { |row| row[:publisher_id] })
                                   .select(:id, :organisation, :product, :synthetic, :slug).to_hash(:id)
        rows.map { |row| merge_publisher(row, publisher_rows.fetch(row[:publisher_id])) }
      end

      # ---- attempts ----

      # Records an attempt. result: EventScoring.score's hash. summary: the stage 1 summary.
      def record_attempt(event_id:, team_id:, practice:, result:, summary:, session_reference: nil,
                         submitted_at: @clock.call)
        id = attempts.insert(
          public_id: self.class.public_id, event_id: event_id, team_id: team_id, practice: practice,
          submitted_at: local(submitted_at), state: result.fetch('state'), path: result['path'],
          score: result.fetch('score'), breakdown_json: JSON.generate(result.fetch('breakdown')),
          suite_id: summary.dig('suite', 'id'), suite_title: summary.dig('suite', 'title'),
          ig_version: summary.dig('ig', 'version'), kit_name: summary.dig('kit', 'name'),
          kit_version: summary.dig('kit', 'version'), inferno_core_version: summary['infernoCoreVersion'],
          validator: summary['validator'], summary_json: SummaryBuilder.canonical_json(summary),
          evidence_digest: SummaryBuilder.digest(summary), session_reference: session_reference
        )
        attempts.where(id: id).first
      end

      # What an attempt list or leaderboard shows: no summary_json.
      ATTEMPT_COLUMNS = %i[id public_id event_id team_id practice submitted_at state path score breakdown_json suite_id
                           suite_title ig_version kit_name kit_version inferno_core_version validator
                           evidence_digest].freeze

      # A team's own attempts, oldest first: the latest LIST_LIMIT.
      def team_attempts(team_id)
        attempts.where(team_id: team_id).select(*ATTEMPT_COLUMNS)
                .order(Sequel.desc(:submitted_at), Sequel.desc(:id)).limit(LIST_LIMIT).all.reverse
      end

      # Ranked standings for an event: listed and unlisted teams alike, each with its best
      # attempt, latest attempt and attempt count (EventScoring.standings). Callers filter.
      # Reads one best and one latest attempt per team (window functions, on both sqlite
      # and Postgres) and a count per team, never every attempt.
      def standings(event_id, practice:)
        scope = attempts.where(event_id: event_id.to_s, practice: practice)
        best = first_per_team(scope.where(state: 'scored'), [Sequel.desc(:score), :submitted_at, :id])
        latest = first_per_team(scope, [Sequel.desc(:submitted_at), Sequel.desc(:id)])
        counts = scope.group_and_count(:team_id).to_hash(:team_id, :count)
        EventScoring.standings(event_teams(event_id), (best + latest).uniq { |row| row[:id] }, counts: counts)
      end

      # ---- shared documents ----

      # Shares a document as the team's current one. An earlier shared document becomes
      # superseded in the same transaction, and its content is deleted there and then: the
      # row stays as a tombstone (Schema.empty_replaced_documents) so its reports still say
      # which document they were about, and its id answers 410.
      def share_document(event_id:, team_id:, attempt_id:, practice:, content_json:, sections:, shared_at: @clock.call)
        db.transaction do
          documents.where(team_id: team_id, status: 'shared').update(status: 'superseded', content_json: '', size_bytes: 0)
          id = documents.insert(
            public_id: self.class.public_id, event_id: event_id, team_id: team_id, attempt_id: attempt_id,
            practice: practice, status: 'shared', content_json: content_json, size_bytes: content_json.bytesize,
            sections_json: JSON.generate(sections), shared_at: local(shared_at)
          )
          find_document_by_id(id)
        end
      end

      # A team unshares its own current document: status withdrawn, content deleted, the row
      # kept as a tombstone. Returns the row; raises NotFound when the team has no document
      # with that id. A document already superseded or withdrawn has no content to remove.
      def unshare_document(public_id, team_id)
        db.transaction do
          row = documents.where(public_id: public_id.to_s, team_id: team_id).select(:id, :status).first
          raise NotFound, 'No document of your team has that reference.' if row.nil?

          if row[:status] == 'shared'
            documents.where(id: row[:id]).update(status: 'withdrawn', content_json: '', size_bytes: 0)
          end
          documents.where(id: row[:id]).select(:public_id, :status).first
        end
      end

      # The team's current shared document id, or nil.
      def team_shared_document(team_id)
        documents.where(team_id: team_id, status: 'shared').select(:public_id, :shared_at).first
      end

      # A document with its team; content_json only when asked for (the Bundle read).
      def find_document(public_id, content: false)
        columns = content ? DOCUMENT_COLUMNS + [:content_json] : DOCUMENT_COLUMNS
        row = documents.where(public_id: public_id.to_s).select(*columns).first
        row && row.merge(team: find_team(row[:team_id]))
      end

      # What the exchange list shows of a document: no content_json.
      DOCUMENT_COLUMNS = %i[id public_id event_id team_id attempt_id practice status size_bytes sections_json
                            shared_at].freeze

      # Current shared documents in an event, oldest share first, at most `limit` (nil for
      # the archive, which copies them all). Content is read one document at a time with
      # document_content.
      def shared_documents(event_id, practice:, limit: LIST_LIMIT)
        rows = documents.where(event_id: event_id.to_s, status: 'shared', practice: practice)
                        .select(*DOCUMENT_COLUMNS).order(:shared_at, :id)
        attach_teams((limit ? rows.limit(limit) : rows).all)
      end

      def document_content(id)
        documents.where(id: id).get(:content_json)
      end

      # document row id => number of reports on it, for an event.
      def report_counts(event_id, practice:)
        reports.where(event_id: event_id.to_s, practice: practice).group_and_count(:document_id)
               .to_hash(:document_id, :count)
      end

      # ---- reports ----

      # One report per reporting team per document: a new report replaces the team's earlier
      # one on that document (and its screenshot), in one transaction; a unique index
      # (Schema.one_report_per_team) holds it under concurrency. storage_limit: the event's
      # total screenshot bytes; a screenshot that would take the event over it raises
      # StorageFull and nothing changes.
      def create_report(event_id:, document_id:, team_id:, practice:, outcome:, note:, screenshot: nil,
                        screenshot_type: nil, created_at: @clock.call, storage_limit: nil)
        raise ArgumentError, "Unknown outcome #{outcome}" unless REPORT_OUTCOMES.include?(outcome)

        id = db.transaction do
          earlier = reports.where(document_id: document_id, team_id: team_id)
          if screenshot && storage_limit
            used = reports.where(event_id: event_id).exclude(id: earlier.select(:id)).sum(:screenshot_bytes).to_i
            raise StorageFull, STORAGE_FULL if used + screenshot.bytesize > storage_limit
          end
          earlier.delete
          reports.insert(
            public_id: self.class.public_id, event_id: event_id, document_id: document_id, team_id: team_id,
            practice: practice, outcome: outcome, note: note,
            screenshot: screenshot && Sequel.blob(screenshot), screenshot_type: screenshot && screenshot_type,
            screenshot_bytes: screenshot&.bytesize, created_at: local(created_at)
          )
        end
        find_report_by_id(id)
      end

      # A report with its team and document rows; the screenshot bytes are left out.
      def find_report(public_id)
        row = reports.where(public_id: public_id.to_s).select(*report_columns).first
        row && decorate_report(row)
      end

      def screenshot(public_id)
        reports.where(public_id: public_id.to_s).exclude(screenshot: nil)
               .select(:event_id, :screenshot, :screenshot_type).first
      end

      def document_reports(document_id)
        attach_report_rows(reports.where(document_id: document_id).select(*report_columns).order(:created_at, :id)
                                  .limit(LIST_LIMIT).all)
      end

      # An event's reports, oldest first, at most `limit` (nil for the archive).
      def event_reports(event_id, practice:, limit: LIST_LIMIT)
        rows = reports.where(event_id: event_id.to_s, practice: practice).select(*report_columns).order(:created_at, :id)
        attach_report_rows((limit ? rows.limit(limit) : rows).all)
      end

      # A team deletes its own report.
      def delete_report(public_id, team_id)
        count = reports.where(public_id: public_id.to_s, team_id: team_id).delete
        raise NotFound, 'No report of yours with that reference.' if count.zero?
      end

      # ---- moderation (rake board:remove_report, board:remove_document) ----

      def remove_report!(public_id)
        reports.where(public_id: public_id.to_s).delete.positive?
      end

      # Removes a shared document and, by cascade, every report on it.
      def remove_document!(public_id)
        db.transaction do
          row = documents.where(public_id: public_id.to_s).first
          next false if row.nil?

          reports.where(document_id: row[:id]).delete
          documents.where(id: row[:id]).delete
          true
        end
      end

      # ---- practice resets ----

      # The marker row for an event, created on first sight with the current time, so the
      # first wipe happens at the first daily boundary after the event is first seen.
      def ensure_event_state(event_id, now: @clock.call)
        return if event_states.where(event_id: event_id).count.positive?

        # ON CONFLICT DO NOTHING (Postgres 9.5+, sqlite 3.24+): another process may insert
        # the same row between the check and the insert, and a unique violation would
        # abort a surrounding Postgres transaction.
        event_states.insert_conflict.insert(event_id: event_id, last_reset_epoch: now.to_i, created_at: local(now))
      end

      # Runs the daily practice wipe when a boundary has passed since the last one. Called
      # lazily on event requests. Returns true when this call wiped.
      def practice_reset_if_due(event, now: @clock.call)
        boundary = event.reset_boundary(now)
        return false if boundary.nil?

        ensure_event_state(event.id, now: now)
        marker = event_states.where(event_id: event.id).get(:last_reset_epoch).to_i
        return false if marker >= boundary.to_i

        practice_reset!(event, now: now, boundary: boundary)
      rescue PracticeOver
        # Practice ended between the caller's clock and the store's (a request at the
        # boundary): nothing to do. The guard inside practice_reset! still refused.
        false
      end

      # Wipes the event's practice attempts, documents and reports; teams and tokens
      # survive. THE GUARD: refuses at or after practice_ends, however it is reached (lazy
      # trigger, rake task, console), so the only code that can empty a board cannot run
      # during the event. The compare-and-set on last_reset_epoch means two processes that
      # both see a boundary pass run the wipe once between them.
      def practice_reset!(event, now: @clock.call, boundary: nil)
        guard_practice!(event, now)
        mark = (boundary || now).to_i
        ensure_event_state(event.id, now: now)
        db.transaction do
          guard_practice!(event, @clock.call)
          claimed = event_states.where(event_id: event.id).where { last_reset_epoch < mark }
                                .update(last_reset_epoch: mark)
          next false if claimed.zero?

          scope = { event_id: event.id, practice: true }
          reports.where(scope).delete
          documents.where(scope).delete
          attempts.where(scope).delete
          true
        end
      end

      private

      # The first row per team in `order`, narrow columns only.
      def first_per_team(scope, order)
        ranked = scope.select(*ATTEMPT_COLUMNS) do
          [Sequel.function(:row_number).over(partition: :team_id, order: order).as(:place)]
        end
        db.from(ranked.as(:ranked)).where(place: 1).select(*ATTEMPT_COLUMNS).all
      end

      def guard_practice!(event, now)
        return unless event.practice_ends.nil? || now >= event.practice_ends

        raise PracticeOver, "Practice for #{event.id} has ended; practice resets no longer run."
      end

      def report_columns
        %i[id public_id event_id document_id team_id practice outcome note screenshot_type screenshot_bytes created_at]
      end

      def find_report_by_id(id)
        row = reports.where(id: id).select(*report_columns).first
        row && decorate_report(row)
      end

      def decorate_report(row)
        attach_report_rows([row]).first
      end

      def attach_report_rows(rows)
        team_rows = (rows.map { |row| row[:team_id] }).uniq.to_h { |id| [id, find_team(id)] }
        document_rows = documents.where(id: rows.map { |row| row[:document_id] }.uniq)
                                 .select(:id, :public_id, :team_id, :status).all.to_h { |row| [row[:id], row] }
        rows.map do |row|
          document = document_rows[row[:document_id]]
          row.merge(team: team_rows[row[:team_id]], document: document,
                    document_team: document && (team_rows[document[:team_id]] || find_team(document[:team_id])))
        end
      end

      def find_document_by_id(id)
        row = documents.where(id: id).select(*DOCUMENT_COLUMNS).first
        row && row.merge(team: find_team(row[:team_id]))
      end

      def attach_teams(rows)
        team_rows = rows.map { |row| row[:team_id] }.uniq.to_h { |id| [id, find_team(id)] }
        rows.map { |row| row.merge(team: team_rows[row[:team_id]]) }
      end

      def with_publisher(row)
        merge_publisher(row, publishers.where(id: row[:publisher_id]).first)
      end

      # A team row with its publisher's public names. The publisher's own token digest is
      # not merged in.
      def merge_publisher(row, publisher)
        row.merge(organisation: publisher[:organisation], product: publisher[:product],
                  synthetic: publisher[:synthetic], slug: publisher[:slug])
      end
    end
  end
end
