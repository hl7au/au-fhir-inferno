# Synthetic demonstration data for the board: `rake board:seed_demo`.
#
# Every name is fictional and labelled ("Synthetic Vendor ...", "(demo)") and every
# publisher is flagged synthetic, which the pages show. Summaries are built from the real
# suite metadata through SummaryBuilder#build, so test IDs, numbers and titles are true;
# only the outcomes are generated, deterministically from the test ID, so a re-seed on the
# same kit versions produces the same counts.
#
# Idempotent: a demo publisher whose slug already exists is left alone, entries and all.
require 'digest'

module InfernoPlatformTemplate
  module ResultsBoard
    class DemoSeed
      DAY = 86_400

      # rates are per mille of tests: fail, error, skip, omit (the rest pass). not_run
      # lists reporting-group positions left unrun, which makes the entry partial.
      PUBLISHERS = [
        {
          slug: 'demo-synthetic-vendor-alpha', organisation: 'Synthetic Vendor Alpha', product: 'Alpha EMR (demo)',
          product_version: '4.2', verification_level: 'self_declared',
          entries: [
            { suite: 'au_core_v200', days_ago: 20, rates: [20, 0, 80, 10] },
            { suite: 'au_ps_v100', days_ago: 18, rates: [0, 0, 40, 30] }
          ]
        },
        {
          slug: 'demo-synthetic-vendor-bravo', organisation: 'Synthetic Vendor Bravo', product: 'Bravo Health Record (demo)',
          product_version: '2026.3', verification_level: 'organisation_verified',
          entries: [
            { suite: 'au_core_v300_preview1', days_ago: 9, rates: [30, 5, 150, 0], not_run: (16..30).to_a },
            { suite: 'au_core_v200', days_ago: 60, rates: [10, 0, 60, 0], withdrawn: true }
          ]
        },
        {
          slug: 'demo-synthetic-vendor-charlie', organisation: 'Synthetic Vendor Charlie',
          product: 'Charlie Clinical Gateway (demo)', product_version: '1.0', verification_level: 'endpoint_verified',
          entries: [
            { suite: 'au_core_v100', days_ago: 430, rates: [40, 10, 120, 0] },
            { suite: 'au_ps_v110_draft', days_ago: 12, rates: [10, 0, 50, 20], not_run: [2, 3] }
          ]
        },
        {
          slug: 'demo-synthetic-vendor-delta', organisation: 'Synthetic Vendor Delta',
          product: 'Delta Patient Summary (demo)', product_version: '0.9', verification_level: 'self_declared',
          entries: [
            { suite: 'au_ps_v100', days_ago: 30, rates: [50, 0, 100, 0], not_run: [3] },
            { suite: 'au_core_v200', days_ago: 25, rates: [15, 0, 300, 0] }
          ]
        },
        {
          slug: 'demo-synthetic-vendor-echo', organisation: 'Synthetic Vendor Echo', product: 'Echo FHIR Server (demo)',
          product_version: '5.1', verification_level: 'self_declared',
          entries: [
            { suite: 'au_core_v300_preview1', days_ago: 75, rates: [90, 10, 200, 0] },
            { suite: 'au_core_v300_preview1', days_ago: 6, rates: [10, 0, 50, 0] }
          ]
        }
      ].freeze

      def initialize(store: Store.new, suites: Inferno::Repositories::TestSuites.new, builder: SummaryBuilder.new,
                     now: Time.now.utc, out: $stdout)
        @store = store
        @suites = suites
        @builder = builder
        @now = now
        @out = out
      end

      def run
        PUBLISHERS.each do |spec|
          if @store.find_publisher(spec[:slug])
            @out.puts "#{spec[:slug]}: already seeded"
            next
          end
          seed_publisher(spec)
        end
      end

      private

      def seed_publisher(spec)
        @store.db.transaction do
          publisher, = @store.create_publisher(
            **spec.slice(:slug, :organisation, :product, :product_version, :verification_level), synthetic: true
          )
          spec[:entries].each { |entry| seed_entry(publisher, entry) }
        end
      end

      def seed_entry(publisher, entry)
        suite = @suites.find(entry[:suite])
        if suite.nil?
          @out.puts "#{publisher[:slug]}: suite #{entry[:suite]} is not loaded here, skipped"
          return
        end

        finished = @now - (entry[:days_ago] * DAY)
        summary = @builder.build(suite, outcomes: outcomes(suite, entry), run_finished_at: finished)
        row = @store.publish(publisher_id: publisher[:id], summary: summary, published_at: finished + 3600)
        row = @store.withdraw!(row[:public_id]) if entry[:withdrawn]
        @out.puts "#{publisher[:slug]}: #{entry[:suite]} #{row[:scope]} #{row[:status]} #{row[:public_id]}"
      end

      def outcomes(suite, entry)
        fail_rate, error_rate, skip_rate, omit_rate = entry[:rates]
        groups = SuiteCatalog.reporting_groups(suite)
        groups.each_with_index.with_object({}) do |(group, index), outcomes|
          next if (entry[:not_run] || []).include?(index)

          SuiteCatalog.tests_in(group).each do |test|
            roll = Digest::SHA256.hexdigest("#{publisher_seed(entry)}:#{test.id}")[0, 8].to_i(16) % 1000
            outcomes[test.database_id.to_s] =
              if roll < fail_rate then 'fail'
              elsif roll < fail_rate + error_rate then 'error'
              elsif roll < fail_rate + error_rate + skip_rate then 'skip'
              elsif roll < fail_rate + error_rate + skip_rate + omit_rate then 'omit'
              else 'pass'
              end
          end
        end
      end

      def publisher_seed(entry)
        "#{entry[:suite]}:#{entry[:days_ago]}:#{entry[:rates].join(',')}"
      end
    end
  end
end
