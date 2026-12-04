# The synthetic demo event: `rake board:seed_demo` runs this after the standing board seed.
#
# Six fictional teams, every name labelled "(synthetic)" and every publisher flagged
# synthetic. Their documents are the AU PS IG's own published example Bundles, read
# verbatim from the IG package that ships inside the au_ps_inferno gem, so every clinical
# code in them is the IG's, not ours. Test outcomes are synthetic and built from the
# real suite metadata; must-support outcomes mirror what the kit's checks would report for
# that document (a custodian or attester check skips when the Composition has none, and the
# optional element and event slice checks warn when those are absent). Scores are then
# computed by EventScoring from those outcomes and documents, never typed in.
#
# The attempt histories cover every state the board shows: a generated-path leader, a
# retrieved-path team, pasted-only teams, failed attempts, an unscored-retry latest attempt
# that does not lower the team, a tie broken by time, and an unlisted team that still uses
# the exchange. Reports carry generated placeholder PNGs that say SYNTHETIC.
#
# Idempotent: a team whose name is already registered in the event is left alone.
require 'rubygems/package'
require 'set'
require 'stringio'
require 'zlib'

module InfernoPlatformTemplate
  module ResultsBoard
    class EventSeed
      EVENT_ID = 'au-ps-demo-2026'.freeze
      IG_PACKAGE = 'lib/au_ps_inferno/igs/hl7.fhir.au.ps-1.0.0.tgz'.freeze
      HOUR = 3600

      AUTOGEN = 'Bundle-aups-referral-endoconsult-autogen.json'.freeze
      CURATED = 'Bundle-aups-referral-endoconsult-curated.json'.freeze
      GP_VISIT = 'Bundle-aups-gpvisit-retrieval.json'.freeze
      BASIC = 'Bundle-aups-basicsummary.json'.freeze
      NO_KNOWN = 'Bundle-aups-noknownx.json'.freeze
      EMPTY_REASON = 'Bundle-aups-section-emptyreason.json'.freeze

      # outcome: pass (default), fail (a bundle validation failure) or infra (the validator
      # errored with an infrastructure message). share: the document goes to the exchange.
      TEAMS = [
        { organisation: 'Team Banksia (synthetic)', product: 'Banksia Summary Service (demo)', listed: true,
          attempts: [{ hours_ago: 56, path: 'pasted', example: BASIC },
                     { hours_ago: 44, path: 'generated', example: AUTOGEN, share: true }] },
        { organisation: 'Team Wattle (synthetic)', product: 'Wattle Clinical Record (demo)', listed: true,
          attempts: [{ hours_ago: 50, path: 'retrieved', example: GP_VISIT, share: true }] },
        { organisation: 'Team Grevillea (synthetic)', product: 'Grevillea Health Exchange (demo)', listed: true,
          attempts: [{ hours_ago: 48, path: 'retrieved', example: CURATED, outcome: 'fail' },
                     { hours_ago: 30, path: 'retrieved', example: CURATED, share: true }] },
        { organisation: 'Team Waratah (synthetic)', product: 'Waratah GP Desktop (demo)', listed: true,
          attempts: [{ hours_ago: 40, path: 'pasted', example: NO_KNOWN, share: true },
                     { hours_ago: 6, path: 'generated', example: NO_KNOWN, outcome: 'infra' }] },
        { organisation: 'Team Kangaroo Paw (synthetic)', product: 'Kangaroo Paw Practice Manager (demo)', listed: true,
          attempts: [{ hours_ago: 36, path: 'pasted', example: BASIC, outcome: 'fail' },
                     { hours_ago: 20, path: 'pasted', example: BASIC }] },
        { organisation: 'Team Bottlebrush (synthetic)', product: 'Bottlebrush Viewer (demo)', listed: false,
          attempts: [{ hours_ago: 26, path: 'pasted', example: EMPTY_REASON }] }
      ].freeze

      # reporter => [document owner, outcome, note, screenshot?]
      REPORTS = [
        ['Team Wattle (synthetic)', 'Team Banksia (synthetic)', 'loaded',
         'Synthetic demo report: all eight sections rendered in our viewer.', true],
        ['Team Grevillea (synthetic)', 'Team Banksia (synthetic)', 'loaded_with_issues',
         'Synthetic demo report: loaded; the pregnancy section showed as untitled.', true],
        ['Team Banksia (synthetic)', 'Team Wattle (synthetic)', 'loaded',
         'Synthetic demo report: loaded, results history in date order.', true],
        ['Team Bottlebrush (synthetic)', 'Team Grevillea (synthetic)', 'failed_to_load',
         'Synthetic demo report: our importer stopped at the attester.', false],
        ['Team Kangaroo Paw (synthetic)', 'Team Waratah (synthetic)', 'loaded', nil, true]
      ].freeze

      COLOURS = [[33, 102, 172], [27, 120, 55], [118, 42, 131], [179, 88, 6], [84, 39, 136], [1, 102, 94]].freeze

      def initialize(store: Store.new, suites: Inferno::Repositories::TestSuites.new, builder: SummaryBuilder.new,
                     event: nil, now: Time.now, out: $stdout, print_tokens: ENV['RESULTS_BOARD_SEED_PRINT_TOKENS'] == 'true')
        @store = store
        @suites = suites
        @builder = builder
        @event = event || EventConfig.find(EVENT_ID)
        @now = now
        @out = out
        @print_tokens = print_tokens
      end

      def run
        return @out.puts("#{EVENT_ID}: no event file, event seed skipped") if @event.nil?

        examples = ig_examples
        return @out.puts("#{EVENT_ID}: AU PS IG package not found in au_ps_inferno, event seed skipped") if examples.nil?

        suite = @suites.find(@event.suites.first)
        return @out.puts("#{EVENT_ID}: suite #{@event.suites.first} is not loaded, event seed skipped") if suite.nil?

        existing = @store.event_teams(@event.id).map { |team| team[:organisation] }.to_set
        seeded = TEAMS.reject { |spec| existing.include?(spec[:organisation]) }
        if seeded.empty?
          @out.puts "#{EVENT_ID}: already seeded"
          return
        end

        @store.ensure_event_state(@event.id, now: @now)
        teams = {}
        @store.db.transaction do
          seeded.each { |spec| teams[spec[:organisation]] = seed_team(spec, suite, examples) }
          seed_reports(teams)
        end
      end

      # name => parsed Bundle, for the example Bundles in the IG package.
      def ig_examples
        spec = Gem.loaded_specs['au_ps_inferno']
        path = spec && File.join(spec.full_gem_path, IG_PACKAGE)
        return nil unless path && File.file?(path)

        wanted = [AUTOGEN, CURATED, GP_VISIT, BASIC, NO_KNOWN, EMPTY_REASON].to_set
        examples = {}
        Zlib::GzipReader.open(path) do |gzip|
          Gem::Package::TarReader.new(gzip).each do |entry|
            name = File.basename(entry.full_name)
            next unless entry.file? && entry.full_name.start_with?('package/example/') && wanted.include?(name)

            examples[name] = JSON.parse(entry.read)
          end
        end
        examples.size == wanted.size ? examples : nil
      end

      private

      def time_at(hours_ago)
        latest = [@now, @event.ends_at - HOUR].min
        [latest - (hours_ago * HOUR), @event.starts_at + 60].max
      end

      def seed_team(spec, suite, examples)
        registered = time_at(spec[:attempts].map { |attempt| attempt[:hours_ago] }.max + 2)
        team, token = @store.create_team(event_id: @event.id, organisation: spec[:organisation], product: spec[:product],
                                         listed: spec[:listed], synthetic: true, registered_at: registered)
        @out.puts "#{spec[:organisation]}: registered#{@print_tokens ? " (team token #{token})" : ''}"
        spec[:attempts].each { |attempt| seed_attempt(team, attempt, suite, examples) }
        team
      end

      def seed_attempt(team, spec, suite, examples)
        document = examples.fetch(spec[:example])
        path = EventScoring::PATHS.find { |candidate| candidate[:key] == spec[:path] }
        outcomes, warned, infra = synthetic_outcomes(suite, path, document, spec[:outcome] || 'pass')
        facts = EventScoring::PATHS.map do |candidate|
          if candidate.equal?(path)
            EventScoring.path_facts(suite, candidate, outcomes: outcomes, warned: warned, infra: infra, document: document)
          else
            EventScoring.path_facts(suite, candidate, outcomes: {})
          end
        end
        result = EventScoring.score(facts, @event.points)
        at = time_at(spec[:hours_ago])
        summary = @builder.build(suite, outcomes: by_database_id(suite, outcomes), run_finished_at: at - 300)
        attempt = @store.record_attempt(event_id: @event.id, team_id: team[:id], practice: @event.practice_time?(at),
                                        result: result, summary: summary, submitted_at: at)
        line = "#{team[:organisation]}: #{spec[:path]} #{result['state']} #{result['score']}"
        if spec[:share]
          content = EventDocument.prepare_for_share(document, nil, apply_redactor: false)
          sections = EventScoring.sections_breakdown(JSON.parse(content), @event.points, EventScoring.section_names)
          shared = @store.share_document(event_id: @event.id, team_id: team[:id], attempt_id: attempt[:id],
                                         practice: attempt[:practice], content_json: content, sections: sections,
                                         shared_at: at)
          line += ", shared #{shared[:public_id]}"
        end
        @out.puts line
      end

      # [outcomes by test id, warned test ids, infra test ids] for one path run on document.
      def synthetic_outcomes(suite, path, document, outcome)
        composition = EventScoring.composition(document) || {}
        outcomes = {}
        warned = Set.new
        infra = Set.new
        EventScoring.path_tests(suite, path).each do |row|
          id = row[:test].id.to_s
          name = EventScoring.last_segment(row[:test])
          outcomes[id] =
            if name.include?('_custodian_') && composition['custodian'].nil? then 'skip'
            elsif name.include?('_attester_') && Array(composition['attester']).empty? then 'skip'
            else 'pass'
            end
          if name.end_with?('composition_optional_ms_populated') &&
             %w[attester custodian identifier text event].any? { |key| composition[key].nil? || composition[key] == [] }
            warned << id
          end
          warned << id if name.end_with?('composition_optional_ms_slices') && Array(composition['event']).empty?
          next unless name.end_with?('bundle_validation_bundle_valid')

          case outcome
          when 'fail' then outcomes[id] = 'fail'
          when 'infra'
            outcomes[id] = 'error'
            infra << id
          end
        end
        [outcomes, warned, infra]
      end

      def by_database_id(suite, outcomes)
        SuiteCatalog.tests_in(suite).each_with_object({}) do |test, all|
          outcome = outcomes[test.id.to_s]
          all[test.database_id.to_s] = outcome if outcome
        end
      end

      def seed_reports(teams)
        REPORTS.each_with_index do |(reporter, owner, outcome, note, screenshot), index|
          reporting = teams[reporter]
          document_team = teams[owner]
          next if reporting.nil? || document_team.nil?

          document = @store.documents.where(team_id: document_team[:id], status: 'shared').first
          next if document.nil?

          image = screenshot ? placeholder(reporter, owner, outcome, COLOURS[index % COLOURS.size]) : nil
          at = [Time.at(document[:shared_at].to_i) + (2 * HOUR), time_at(1)].min
          report = @store.create_report(event_id: @event.id, document_id: document[:id], team_id: reporting[:id],
                                        practice: document[:practice], outcome: outcome, note: note,
                                        screenshot: image, screenshot_type: image && 'image/png', created_at: at)
          @out.puts "#{reporter} reported #{outcome} on #{owner}: #{report[:public_id]}"
        end
      end

      def placeholder(reporter, owner, outcome, colour)
        short = ->(name) { name.sub(' (synthetic)', '').sub('Team ', '') }
        PlaceholderPng.new(360, 200, [246, 246, 246])
                      .rect(0, 0, 360, 34, colour)
                      .text(10, 10, "#{short.call(reporter)} viewer", [255, 255, 255])
                      .rect(14, 50, 332, 1, [200, 200, 200])
                      .text(14, 62, "Loaded: #{short.call(owner)}", [40, 40, 40])
                      .text(14, 86, outcome.tr('_', ' '), [40, 40, 40])
                      .rect(14, 112, 220, 10, [210, 210, 210]).rect(14, 128, 280, 10, [210, 210, 210])
                      .rect(14, 144, 180, 10, [210, 210, 210])
                      .text(14, 172, 'SYNTHETIC DEMO', [180, 30, 30])
                      .to_png
      end
    end
  end
end
