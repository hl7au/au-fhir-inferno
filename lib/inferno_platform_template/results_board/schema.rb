# The board's own tables, in Inferno's database, prefixed board_.
#
# WHY A BOOT-TIME STEP AND NOT db/migrate
#
# db/migrate is applied only by `rake db:migrate` when RESULT_DURATION_ENABLED=true, with
# a hard-coded Postgres connection, so it never runs for the in-memory sqlite test
# database and is deliberately not run in prod. The board instead creates its tables with
# CREATE TABLE IF NOT EXISTS: from config.ru when the feature is enabled, from
# `rake db:migrate` when it is enabled, and from the board rake tasks. Every statement is
# idempotent, so several web pods booting at once is safe, and nothing here touches
# Inferno's own tables or its schema_info version.
#
# Nothing references test_sessions: entries must outlive the session (DeleteOldSessions
# purges sessions), and the only link back is a one-way FeedbackReference.
#
# A later change to these tables adds a new, separately idempotent step below (an
# add_column guarded by a column check), never an edit to an existing create_table?.
require 'json'
require 'sequel'

module InfernoPlatformTemplate
  module ResultsBoard
    module Schema
      PUBLISHERS = :board_publishers
      ENTRIES = :board_entries
      EVENT_STATES = :board_event_states
      TEAMS = :board_teams
      ATTEMPTS = :board_attempts
      DOCUMENTS = :board_documents
      REPORTS = :board_reports

      module_function

      def ensure!(db = Inferno::Application['db.connection'])
        attempts = 0
        begin
          attempts += 1
          # create_table? checks table_exists? first when a table has indexes, so the
          # table and its indexes are created in one transaction (DDL is transactional on
          # both Postgres and sqlite) and a pod that dies halfway leaves nothing behind.
          db.transaction do
            create_publishers(db)
            create_entries(db)
          end
          # Event mode (stage 2): new tables only, each its own idempotent create.
          db.transaction do
            create_event_states(db)
            create_teams(db)
            create_attempts(db)
            create_documents(db)
            create_reports(db)
          end
          # Later steps: each checks whether it has run, and runs in its own transaction.
          db.transaction { add_publisher_name_keys(db) }
          db.transaction { empty_replaced_documents(db) }
          db.transaction { one_report_per_team(db) }
          db.transaction { add_entry_required_counts(db) }
        rescue Sequel::DatabaseError
          # Another pod won the create race between the existence check and the create.
          # A second pass sees the tables and does nothing.
          retry if attempts < 3
          raise
        end
        db
      end

      def create_publishers(db)
        db.create_table?(PUBLISHERS) do
          primary_key :id
          # Public, stable and never derived from anything secret.
          String :slug, size: 80, null: false, unique: true
          String :organisation, size: 120, null: false
          String :product, size: 120, null: false
          String :product_version, size: 40
          # self_declared, endpoint_verified or organisation_verified. Only self_declared
          # is reachable through the UI; the others are set by seed or rake task.
          String :verification_level, size: 32, null: false, default: 'self_declared'
          # SHA-256 (hex) of a 256-bit random management token. The token itself is shown
          # once, at first publish, and never stored.
          String :token_digest, size: 64, null: false
          # Seeded demonstration publishers, labelled as such on every page.
          TrueClass :synthetic, null: false, default: false
          DateTime :created_at, null: false
          DateTime :updated_at, null: false
        end
      end

      def create_entries(db)
        db.create_table?(ENTRIES) do
          primary_key :id
          # The only identifier any endpoint returns: random, not sequential and not
          # derived from the session.
          String :public_id, size: 32, null: false, unique: true
          foreign_key :publisher_id, PUBLISHERS, null: false, on_delete: :cascade
          String :suite_id, size: 255, null: false
          String :suite_title, size: 255, null: false
          String :suite_version, size: 64
          String :ig_short_name, size: 64
          String :ig_package, size: 128
          String :ig_version, size: 64
          String :kit_name, size: 128
          String :kit_version, size: 64
          String :inferno_core_version, size: 64
          String :validator, size: 128
          String :terminology_server, size: 255
          DateTime :run_finished_at, null: false
          DateTime :published_at, null: false
          DateTime :expires_at, null: false
          # published, superseded or withdrawn.
          String :status, size: 16, null: false
          DateTime :status_changed_at
          # full_suite or partial.
          String :scope, size: 16, null: false
          String :summary_json, text: true, null: false
          # SHA-256 (hex) of the canonical summary JSON, shown on the entry.
          String :evidence_digest, size: 64, null: false
          # FeedbackReference.for(session_id): lets maintainers correlate with traces.
          # Never returned by any endpoint. Null for seeded entries.
          String :session_reference, size: 40

          index [:suite_id, :status]
          index :publisher_id
          # One live entry per publisher per suite. Partial unique indexes work on both
          # sqlite (3.8+) and Postgres; superseded and withdrawn rows are kept as history.
          index [:publisher_id, :suite_id], unique: true, where: { status: 'published' },
                                            name: :board_entries_one_live
        end
      end

      def column?(db, table, column)
        db.schema(table, reload: true).any? { |name, _| name == column }
      end

      # board_publishers.name_key: "<scope>|<organisation>|<product>", folded by
      # Declaration.name_key, with a unique index, so a name pair belongs to the first
      # publisher that used it even when two publishes race. scope is "board" for the
      # standing boards and "event:<id>" for a team. Existing rows are backfilled oldest
      # first; a later duplicate keeps a null key (it still works by slug and token, but
      # its names belong to the first).
      def add_publisher_name_keys(db)
        return if column?(db, PUBLISHERS, :name_key)

        db.alter_table(PUBLISHERS) { add_column :name_key, String, size: 300 }
        events = db[TEAMS].select_hash(:publisher_id, :event_id)
        taken = {}
        db[PUBLISHERS].select(:id, :organisation, :product).order(:id).all.each do |row|
          scope = events.key?(row[:id]) ? "event:#{events[row[:id]]}" : 'board'
          key = Declaration.name_key(scope, row[:organisation], row[:product])
          next if taken[key]

          taken[key] = true
          db[PUBLISHERS].where(id: row[:id]).update(name_key: key)
        end
        db.alter_table(PUBLISHERS) { add_index :name_key, unique: true, name: :board_publishers_name_key }
      end

      # A superseded or unshared document keeps its row as a tombstone (reports still say
      # which document they were about, and that it is gone) with its content deleted:
      # content_json is emptied to '' and size_bytes to 0. Emptied rather than nulled because
      # content_json is NOT NULL, and sqlite can only drop NOT NULL by rebuilding the table,
      # which inside a transaction repoints board_reports' foreign key at the old copy.
      # Idempotent: rows written before this step get their superseded content removed.
      def empty_replaced_documents(db)
        db[DOCUMENTS].exclude(status: 'shared').exclude(content_json: '').update(content_json: '', size_bytes: 0)
      end

      # One report per reporting team per document: older duplicates (from before this
      # rule) are deleted, keeping each team's latest, then a unique index holds the rule.
      def one_report_per_team(db)
        return if db.indexes(REPORTS).key?(:board_reports_one_per_team)

        latest = db[REPORTS].group(:document_id, :team_id).select { max(:id) }
        db[REPORTS].exclude(id: latest).delete
        db.alter_table(REPORTS) { add_index %i[document_id team_id], unique: true, name: :board_reports_one_per_team }
      end

      # The required-test counts by outcome, copied out of summary_json at publish, so a board
      # list reads a few integers per row instead of parsing every summary. Rows written
      # before the columns existed are backfilled from their summary (only rows still null,
      # so this is idempotent).
      REQUIRED_COUNTS = %w[pass fail error skip omit not_run].to_h { |outcome| [outcome, :"required_#{outcome}"] }.freeze

      def add_entry_required_counts(db)
        unless column?(db, ENTRIES, :required_pass)
          db.alter_table(ENTRIES) { REQUIRED_COUNTS.each_value { |column| add_column column, Integer } }
        end
        db[ENTRIES].where(required_pass: nil).select(:id, :summary_json).all.each do |row|
          required = JSON.parse(row[:summary_json]).dig('totals', 'required') || {}
          db[ENTRIES].where(id: row[:id]).update(REQUIRED_COUNTS.to_h { |outcome, column| [column, required[outcome].to_i] })
        end
      end

      # One row per event id seen: the practice reset marker. last_reset_epoch is Unix
      # seconds (an integer, so the compare-and-set in Store#practice_reset! is the same on
      # sqlite and Postgres, which compare timestamps differently).
      def create_event_states(db)
        db.create_table?(EVENT_STATES) do
          primary_key :id
          String :event_id, size: 64, null: false, unique: true
          Integer :last_reset_epoch, null: false
          DateTime :created_at, null: false
        end
      end

      # A team is a publisher registered in one event. token_digest is the SHA-256 of the
      # team token (also the publisher's management token), unique so a bearer token finds
      # its team; the token itself is shown once and never stored.
      def create_teams(db)
        db.create_table?(TEAMS) do
          primary_key :id
          String :public_id, size: 32, null: false, unique: true
          String :event_id, size: 64, null: false
          foreign_key :publisher_id, PUBLISHERS, null: false, on_delete: :cascade
          String :token_digest, size: 64, null: false, unique: true
          # Shown on the public event board, by the team's choice. Unlisted teams still
          # submit and use the exchange, and their names are never public.
          TrueClass :listed, null: false, default: true
          DateTime :registered_at, null: false

          index :event_id
        end
      end

      # Every submission, scored or not. Outcomes and versions only: no session ID, no
      # messages, no document (unless shared, which is board_documents).
      def create_attempts(db)
        db.create_table?(ATTEMPTS) do
          primary_key :id
          String :public_id, size: 32, null: false, unique: true
          String :event_id, size: 64, null: false
          foreign_key :team_id, TEAMS, null: false, on_delete: :cascade
          # Made before practice_ends: wiped by practice resets and never on the live board.
          TrueClass :practice, null: false, default: false
          DateTime :submitted_at, null: false
          # scored, failed, not_validated or unscored_retry.
          String :state, size: 16, null: false
          # generated, retrieved or pasted (the scored path, or the path shown when none passed).
          String :path, size: 16
          Integer :score, null: false, default: 0
          String :breakdown_json, text: true, null: false
          String :suite_id, size: 255, null: false
          String :suite_title, size: 255
          String :ig_version, size: 64
          String :kit_name, size: 128
          String :kit_version, size: 64
          String :inferno_core_version, size: 64
          String :validator, size: 128
          # The stage 1 summary of the session at submission and its SHA-256.
          String :summary_json, text: true, null: false
          String :evidence_digest, size: 64, null: false
          # FeedbackReference.for(session_id), for maintainers' trace correlation. Never
          # returned and never archived. Null for seeded attempts.
          String :session_reference, size: 40

          index [:event_id, :practice]
          index :team_id
        end
      end

      # A shared interop document: the one place FHIR content leaves a session. Stored as
      # re-serialised JSON of the parsed Bundle (EventDocument), never raw bytes.
      def create_documents(db)
        db.create_table?(DOCUMENTS) do
          primary_key :id
          String :public_id, size: 32, null: false, unique: true
          String :event_id, size: 64, null: false
          foreign_key :team_id, TEAMS, null: false, on_delete: :cascade
          foreign_key :attempt_id, ATTEMPTS, on_delete: :set_null
          TrueClass :practice, null: false, default: false
          # shared (the team's current document), superseded by a later share, or withdrawn
          # by its team. Only a shared document has content (empty_replaced_documents).
          String :status, size: 16, null: false
          String :content_json, text: true, null: false
          Integer :size_bytes, null: false
          # The sections breakdown (counts and IG section codes) at share time.
          String :sections_json, text: true, null: false
          DateTime :shared_at, null: false

          index [:event_id, :status]
          index [:team_id], unique: true, where: { status: 'shared' }, name: :board_documents_one_shared
        end
      end

      # A report by one team on loading another team's shared document. The screenshot is
      # stored as bytes, its type detected from magic bytes (Screenshot).
      def create_reports(db)
        db.create_table?(REPORTS) do
          primary_key :id
          String :public_id, size: 32, null: false, unique: true
          String :event_id, size: 64, null: false
          foreign_key :document_id, DOCUMENTS, null: false, on_delete: :cascade
          foreign_key :team_id, TEAMS, null: false, on_delete: :cascade
          TrueClass :practice, null: false, default: false
          # loaded, loaded_with_issues or failed_to_load.
          String :outcome, size: 24, null: false
          String :note, text: true
          File :screenshot
          String :screenshot_type, size: 16
          Integer :screenshot_bytes
          DateTime :created_at, null: false

          index :document_id
          index :event_id
        end
      end
    end
  end
end
