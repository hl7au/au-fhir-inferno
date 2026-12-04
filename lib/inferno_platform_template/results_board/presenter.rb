# Store rows to public JSON. This is the single allowlist for board output: every API
# response, the badge and the TestReport read entries through it, so a new column is
# private until it is named here. Never named: internal row IDs, the publisher's token
# digest and the entry's session reference.
require 'json'
require 'time'

module InfernoPlatformTemplate
  module ResultsBoard
    module Presenter
      module_function

      def entry_url(base_url, public_id)
        "#{base_url}/board/entry/?id=#{public_id}"
      end

      def badge_url(base_url, public_id)
        "#{base_url}/board/badges/#{public_id}.svg"
      end

      def expired?(row, now = Time.now)
        row[:expires_at] <= now
      end

      # live, superseded, withdrawn or expired: what a reader should make of the entry now.
      def state(row, now = Time.now)
        return row[:status] unless row[:status] == 'published'

        expired?(row, now) ? 'expired' : 'live'
      end

      def publisher(row)
        {
          slug: row[:slug], organisation: row[:organisation], product: row[:product],
          productVersion: row[:product_version], verificationLevel: row[:verification_level],
          synthetic: row[:synthetic] ? true : false
        }
      end

      def summary(row)
        JSON.parse(row[:summary_json])
      end

      # All a withdrawn entry still says, on every read route: that it existed and was
      # withdrawn, and when. No names, counts, tests or digest.
      def withdrawn(row)
        { id: row[:public_id], status: 'withdrawn', statusChangedAt: iso(row[:status_changed_at]) }
      end

      def withdrawn?(row)
        row[:status] == 'withdrawn'
      end

      # A board row: names, scope and required counts only. No rank, score or position. Read
      # from the denormalised count columns, never from summary_json.
      def board_row(row, base_url, now = Time.now)
        {
          id: row[:public_id], url: entry_url(base_url, row[:public_id]),
          publisher: publisher(row[:publisher]), scope: row[:scope], state: state(row, now),
          totals: { 'required' => Schema::REQUIRED_COUNTS.to_h { |outcome, column| [outcome, row[column].to_i] } },
          kit: { name: row[:kit_name], version: row[:kit_version] },
          ig: { shortName: row[:ig_short_name], package: row[:ig_package], version: row[:ig_version] },
          runFinishedAt: iso(row[:run_finished_at]), publishedAt: iso(row[:published_at]),
          expiresAt: iso(row[:expires_at])
        }
      end

      def entry(row, base_url, now = Time.now)
        doc = summary(row)
        {
          id: row[:public_id], url: entry_url(base_url, row[:public_id]),
          badgeUrl: badge_url(base_url, row[:public_id]),
          status: row[:status], state: state(row, now), expired: expired?(row, now),
          statusChangedAt: iso(row[:status_changed_at]),
          publisher: publisher(row[:publisher]),
          suite: doc['suite'], ig: doc['ig'], kit: doc['kit'],
          infernoCoreVersion: doc['infernoCoreVersion'], validator: doc['validator'],
          terminologyServer: doc['terminologyServer'], suiteOptions: doc['suiteOptions'],
          scope: row[:scope], runFinishedAt: iso(row[:run_finished_at]),
          publishedAt: iso(row[:published_at]), expiresAt: iso(row[:expires_at]),
          totals: doc['totals'], groups: doc['groups'], notRunGroups: doc['notRunGroups'], tests: doc['tests'],
          evidenceDigest: row[:evidence_digest],
          evidence: 'SHA-256 of the canonical JSON (keys sorted, no whitespace) of the summary document ' \
                    'returned at summaryUrl.',
          summaryUrl: "#{base_url}/board/api/entries/#{row[:public_id]}/summary",
          testReportUrl: "#{base_url}/board/fhir/TestReport/#{row[:public_id]}",
          tested: tested_line(row),
          notice: NOTICE
        }
      end

      # "Tested with AU Core Test Kit 1.5.0 against AU Core 2.0.0 on 4 Dec 2026": the only
      # claim the board makes.
      def tested_line(row)
        "Tested with #{row[:kit_name]} #{row[:kit_version]} against #{row[:ig_short_name]} #{row[:ig_version]} " \
          "on #{row[:run_finished_at].utc.strftime('%-d %b %Y')}"
      end

      def iso(time)
        time&.utc&.iso8601
      end
    end
  end
end
