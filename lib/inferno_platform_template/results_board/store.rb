# The only code that reads or writes the board_ tables. Rows go out as plain hashes;
# Presenter decides which of their fields are public.
require 'digest'
require 'json'
require 'openssl'
require 'rack/utils'
require 'securerandom'
require 'time'
require_relative 'schema'

module InfernoPlatformTemplate
  module ResultsBoard
    class Store
      class Forbidden < StandardError; end
      class NotFound < StandardError; end
      # The organisation and product pair already belongs to another publisher.
      class NameTaken < StandardError; end

      BOARD_SCOPE = 'board'.freeze
      NAME_TAKEN = 'These organisation and product names are already on the board under another publisher. If ' \
                   'they are yours, publish as that publisher with its publisher reference and management token; ' \
                   'otherwise choose different names.'.freeze

      STATUSES = %w[published superseded withdrawn].freeze
      # The most rows any list route returns, in a stable order. Reads are not rate limited
      # here; that belongs at the gateway.
      LIST_LIMIT = 500
      # A TestReport search returns whole TestReports, so it returns fewer.
      SEARCH_LIMIT = 50
      # What a board list shows of an entry: no summary_json.
      LIST_COLUMNS = (%i[id public_id publisher_id suite_id suite_title ig_short_name ig_package ig_version kit_name
                         kit_version scope status run_finished_at published_at expires_at] +
                      Schema::REQUIRED_COUNTS.values).freeze

      def self.token_digest(token)
        Digest::SHA256.hexdigest(token.to_s)
      end

      # A 256-bit management token, base64url without padding (43 characters).
      def self.new_token
        SecureRandom.urlsafe_base64(32)
      end

      # Times are written in local time, which is how Inferno writes its own: Postgres
      # DateTime columns are timestamp without time zone and Sequel reads them back as
      # local time, so a UTC-shifted write would come back wrong off a UTC host. Expiry is
      # compared in Ruby, not SQL, because sqlite compares these columns as strings.
      def initialize(db = nil, clock: -> { Time.now })
        @db = db
        @clock = clock
      end

      def db
        @db ||= Inferno::Application['db.connection']
      end

      def publishers
        db[Schema::PUBLISHERS]
      end

      def entries
        db[Schema::ENTRIES]
      end

      # Creates a publisher. Returns [publisher_row, token]; the token is shown once.
      # name_scope: BOARD_SCOPE, or "event:<id>" for a team. Raises NameTaken (with
      # taken_message) when the folded name pair already has a publisher in that scope; the
      # unique index on name_key makes this hold when two creates race.
      def create_publisher(organisation:, product:, product_version: nil, verification_level: 'self_declared',
                           synthetic: false, slug: nil, token: self.class.new_token, name_scope: BOARD_SCOPE,
                           taken_message: NAME_TAKEN)
        now = local(@clock.call)
        key = Declaration.name_key(name_scope, organisation, product)
        raise NameTaken, taken_message unless publishers.where(name_key: key).empty?

        id = begin
          # A savepoint, so a lost race leaves a surrounding Postgres transaction usable.
          db.transaction(savepoint: true) do
            publishers.insert(
              slug: slug || unique_slug(organisation, product), name_key: key,
              organisation: organisation, product: product, product_version: product_version,
              verification_level: verification_level, token_digest: self.class.token_digest(token),
              synthetic: synthetic, created_at: now, updated_at: now
            )
          end
        rescue Sequel::UniqueConstraintViolation
          raise NameTaken, taken_message unless publishers.where(name_key: key).empty?

          raise
        end
        [publishers.where(id: id).first, token]
      end

      def find_publisher(slug)
        publishers.where(slug: slug.to_s).first
      end

      # The publisher, if the token matches. Constant-time comparison of the digests.
      def authenticate_publisher(slug, token)
        publisher = find_publisher(slug)
        unless publisher && Rack::Utils.secure_compare(publisher[:token_digest], self.class.token_digest(token))
          raise Forbidden, 'The publisher reference or management token is not right.'
        end

        publisher
      end

      def update_publisher(publisher_id, **fields)
        publishers.where(id: publisher_id).update(fields.merge(updated_at: local(@clock.call)))
      end

      def set_verification(slug, level)
        raise ArgumentError, "Unknown verification level #{level}" unless Declaration::VERIFICATION_LEVELS.include?(level)

        count = publishers.where(slug: slug.to_s).update(verification_level: level, updated_at: local(@clock.call))
        raise NotFound, "No publisher #{slug}" if count.zero?
      end

      # Stores a summary as the publisher's live entry for its suite. An earlier live entry
      # for the same suite becomes superseded, in the same transaction, before the insert,
      # so the partial unique index (one live entry per publisher per suite) always holds.
      def publish(publisher_id:, summary:, session_reference: nil, published_at: @clock.call, status: 'published')
        run_finished_at = local(Time.iso8601(summary.fetch('runFinishedAt')))
        published_at = local(published_at)
        public_id = SecureRandom.alphanumeric(22)
        db.transaction do
          if status == 'published'
            entries.where(publisher_id: publisher_id, suite_id: summary.dig('suite', 'id'), status: 'published')
                   .update(status: 'superseded', status_changed_at: published_at)
          end
          entries.insert(
            public_id: public_id, publisher_id: publisher_id,
            suite_id: summary.dig('suite', 'id'), suite_title: summary.dig('suite', 'title'),
            suite_version: summary.dig('suite', 'version'),
            ig_short_name: summary.dig('ig', 'shortName'), ig_package: summary.dig('ig', 'package'),
            ig_version: summary.dig('ig', 'version'),
            kit_name: summary.dig('kit', 'name'), kit_version: summary.dig('kit', 'version'),
            inferno_core_version: summary['infernoCoreVersion'],
            validator: summary['validator'], terminology_server: summary['terminologyServer'],
            run_finished_at: run_finished_at, published_at: published_at,
            expires_at: local(expiry_for(run_finished_at)),
            status: status, status_changed_at: status == 'published' ? nil : published_at,
            scope: summary.fetch('scope'),
            **Schema::REQUIRED_COUNTS.to_h { |outcome, column| [column, summary.dig('totals', 'required', outcome).to_i] },
            summary_json: SummaryBuilder.canonical_json(summary),
            evidence_digest: SummaryBuilder.digest(summary),
            session_reference: session_reference
          )
        end
        find_entry(public_id)
      end

      # Withdraws a live (or superseded) entry, given its publisher's management token.
      def withdraw(public_id, token)
        entry = find_entry(public_id)
        raise NotFound, 'No such entry.' if entry.nil?

        unless Rack::Utils.secure_compare(entry[:publisher][:token_digest], self.class.token_digest(token))
          raise Forbidden, 'The management token is not right for this entry.'
        end

        withdraw!(public_id)
      end

      # Moderator path (rake board:withdraw): no token.
      def withdraw!(public_id)
        entries.where(public_id: public_id.to_s).exclude(status: 'withdrawn')
               .update(status: 'withdrawn', status_changed_at: local(@clock.call))
        find_entry(public_id)
      end

      # The entry with its publisher row under :publisher, or nil.
      def find_entry(public_id)
        row = entries.where(public_id: public_id.to_s).first
        row && attach_publisher(row)
      end

      # Live (published, unexpired) entries for a suite, alphabetical by organisation then
      # product: at most `limit`, the most recently published if there are more. Only
      # LIST_COLUMNS are read, unless summaries: true (the TestReport search). Expiry is
      # compared in SQL against a local time, which both databases store and compare the
      # same way (see initialize), and checked again here. The alphabetical sort is done here
      # rather than in SQL so sqlite and Postgres collate alike.
      def live_entries(suite_id: nil, now: @clock.call, limit: LIST_LIMIT, summaries: false)
        scope = live_scope(now)
        scope = scope.where(suite_id: suite_id.to_s) if suite_id
        columns = summaries ? LIST_COLUMNS + %i[summary_json evidence_digest inferno_core_version validator
                                               terminology_server status_changed_at suite_version] : LIST_COLUMNS
        rows = scope.select(*columns).order(Sequel.desc(:published_at), Sequel.desc(:id)).limit(limit).all
                    .select { |row| row[:expires_at] > now }
        publisher_rows = publishers.where(id: rows.map { |row| row[:publisher_id] }.uniq).to_h { |row| [row[:id], row] }
        rows.each { |row| row[:publisher] = publisher_rows.fetch(row[:publisher_id]) }
            .sort_by { |row| [row[:publisher][:organisation].downcase, row[:publisher][:product].downcase, row[:public_id]] }
      end

      # One row per suite with at least one live entry, counted in SQL, at most LIST_LIMIT.
      def boards(now: @clock.call)
        counts = live_scope(now).group(:suite_id).order(:suite_id).limit(LIST_LIMIT).select(
          :suite_id, Sequel.function(:count, :id).as(:entry_count),
          Sequel.function(:sum, Sequel.case({ { scope: 'full_suite' } => 1 }, 0)).as(:full_suite_count),
          Sequel.function(:max, :id).as(:latest_id)
        ).all
        latest = entries.where(id: counts.map { |row| row[:latest_id] })
                        .select(:id, :suite_title, :ig_short_name, :ig_package, :ig_version).to_hash(:id)
        counts.map do |row|
          title = latest.fetch(row[:latest_id])
          {
            suite_id: row[:suite_id], suite_title: title[:suite_title], ig_short_name: title[:ig_short_name],
            ig_package: title[:ig_package], ig_version: title[:ig_version], entry_count: row[:entry_count].to_i,
            full_suite_count: row[:full_suite_count].to_i
          }
        end.sort_by { |board| [board[:ig_short_name].to_s, board[:suite_id]] }
      end

      def expiry_for(run_finished_at)
        months = ResultsBoard.expiry_months
        date = run_finished_at.utc.to_date >> months
        Time.utc(date.year, date.month, date.day, run_finished_at.utc.hour, run_finished_at.utc.min, run_finished_at.utc.sec)
      end

      private

      def local(time)
        time.getlocal
      end

      def live_scope(now)
        entries.where(status: 'published').where { expires_at > Sequel.lit('?', now.getlocal) }
      end

      def attach_publisher(row)
        row.merge(publisher: publishers.where(id: row[:publisher_id]).first)
      end

      def unique_slug(organisation, product)
        base = "#{organisation} #{product}".downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-+|-+\z/, '')[0, 60]
        base = 'publisher' if base.empty?
        loop do
          slug = "#{base.sub(/-+\z/, '')}-#{SecureRandom.hex(3)}"
          return slug if publishers.where(slug: slug).empty?
        end
      end
    end
  end
end
