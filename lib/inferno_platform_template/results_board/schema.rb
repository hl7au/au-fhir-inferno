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
require 'sequel'

module InfernoPlatformTemplate
  module ResultsBoard
    module Schema
      PUBLISHERS = :board_publishers
      ENTRIES = :board_entries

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
    end
  end
end
