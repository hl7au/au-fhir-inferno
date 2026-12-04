require 'erb'
require_relative 'support/results_board_support'

# The board's footprint on the rest of the platform: its tables, its footer link, its
# seed and the words it is allowed to use.
RSpec.describe InfernoPlatformTemplate::ResultsBoard, :results_board do
  let(:db) { Inferno::Application['db.connection'] }

  describe 'schema' do
    it 'is idempotent and keeps to board_ tables' do
      before = db.tables.reject { |table| table.to_s.start_with?('board_') }
      3.times { RB::Schema.ensure! }
      expect(db.tables.reject { |table| table.to_s.start_with?('board_') }).to match_array(before)
      expect(db.tables).to include(:board_publishers, :board_entries)
      expect(db.schema(:board_entries).map(&:first)).not_to include(:test_session_id, :session_id)
    end
  end

  describe 'schema upgrade' do
    # A database created before the later Schema steps: the original create_ methods only.
    let(:old) do
      Sequel.sqlite.tap do |database|
        %i[create_publishers create_entries create_event_states create_teams create_attempts create_documents
           create_reports].each { |step| RB::Schema.send(step, database) }
      end
    end
    let(:now) { Time.now }

    def old_publisher(slug, organisation: 'Vendor', product: 'EMR')
      old[:board_publishers].insert(slug: slug, organisation: organisation, product: product,
                                    verification_level: 'self_declared', token_digest: 'a' * 64, synthetic: false,
                                    created_at: now, updated_at: now)
    end

    it 'backfills name keys oldest first, leaving a later duplicate without one, and runs once' do
      first = old_publisher('first')
      second = old_publisher('second', organisation: ' VENDOR ')
      team_publisher = old_publisher('team', organisation: 'Vendor')
      old[:board_teams].insert(public_id: 'T' * 22, event_id: 'some-event', publisher_id: team_publisher,
                               token_digest: 'b' * 64, listed: true, registered_at: now)
      2.times { RB::Schema.ensure!(old) }
      keys = old[:board_publishers].to_hash(:id, :name_key)
      expect(keys).to eq(first => 'board|vendor|emr', second => nil, team_publisher => 'event:some-event|vendor|emr')
      expect { old_publisher('third').then { |id| old[:board_publishers].where(id: id).update(name_key: 'board|vendor|emr') } }
        .to raise_error(Sequel::UniqueConstraintViolation)
    end

    it 'backfills the required-test counts of entries published before the count columns' do
      publisher = old_publisher('counted')
      summary = { 'totals' => { 'required' => { 'pass' => 7, 'fail' => 2, 'error' => 0, 'skip' => 1, 'omit' => 0,
                                                'not_run' => 3 } } }
      old[:board_entries].insert(public_id: 'E' * 22, publisher_id: publisher, suite_id: 'au_core_v200', suite_title: 'X',
                                 run_finished_at: now, published_at: now, expires_at: now + 86_400, status: 'published',
                                 scope: 'partial', summary_json: JSON.generate(summary), evidence_digest: 'c' * 64)
      2.times { RB::Schema.ensure!(old) }
      expect(old[:board_entries].select_map(%i[required_pass required_fail required_skip required_not_run]))
        .to eq([[7, 2, 1, 3]])
    end

    it 'deletes the content of documents superseded before tombstones existed' do
      team = old[:board_teams].insert(public_id: 'T' * 22, event_id: 'some-event', publisher_id: old_publisher('team'),
                                      token_digest: 'b' * 64, listed: true, registered_at: now)
      %w[shared superseded].each_with_index do |status, index|
        old[:board_documents].insert(public_id: index.to_s * 22, event_id: 'some-event', team_id: team, status: status,
                                     content_json: '{"resourceType":"Bundle"}', size_bytes: 24, sections_json: '{}',
                                     shared_at: now)
      end
      RB::Schema.ensure!(old)
      expect(old[:board_documents].order(:id).select_map(%i[status content_json size_bytes]))
        .to eq([['shared', '{"resourceType":"Bundle"}', 24], ['superseded', '', 0]])
    end

    it 'keeps each team\'s latest report per document, then holds one per team with a unique index' do
      team = old[:board_teams].insert(public_id: 'T' * 22, event_id: 'some-event', publisher_id: old_publisher('team'),
                                      token_digest: 'b' * 64, listed: true, registered_at: now)
      document = old[:board_documents].insert(public_id: 'D' * 22, event_id: 'some-event', team_id: team, status: 'shared',
                                              content_json: '{}', size_bytes: 2, sections_json: '{}', shared_at: now)
      %w[failed_to_load loaded_with_issues loaded].each_with_index do |outcome, index|
        old[:board_reports].insert(public_id: index.to_s * 22, event_id: 'some-event', document_id: document,
                                   team_id: team, outcome: outcome, created_at: now)
      end
      2.times { RB::Schema.ensure!(old) }
      expect(old[:board_reports].select_map(:outcome)).to eq(['loaded'])
      expect(old.indexes(:board_reports)).to include(:board_reports_one_per_team)
    end
  end

  describe 'session link' do
    let(:suites) do
      %w[au_core_v200 au_ps_v100 au_core_ci_build basic].map do |id|
        Struct.new(:id, :links).new(id, [{ label: 'Give feedback', url: '/feedback/' }])
      end
    end

    it 'adds the publish link to AU suites only while enabled, once' do
      RB::SessionLink.apply!(suites, enabled: true, events: [])
      RB::SessionLink.apply!(suites, enabled: true, events: [])
      labels = suites.to_h { |suite| [suite.id, suite.links.map { |link| link[:label] }] }
      expect(labels['au_core_v200']).to eq(['Give feedback', 'Publish this result'])
      expect(labels['au_ps_v100']).to eq(['Give feedback', 'Publish this result'])
      expect(labels['au_core_ci_build']).to eq(['Give feedback'])
      expect(labels['basic']).to eq(['Give feedback'])
      RB::SessionLink.apply!(suites, enabled: false)
      expect(suites.first.links.map { |link| link[:label] }).to eq(['Give feedback'])
    end

    it 'adds a submit link for each open event that accepts the suite, and none once it has ended' do
      event = RB::EventConfig.find('au-ps-demo-2026')
      during = event.starts_at + 60
      2.times { RB::SessionLink.apply!(suites, enabled: true, events: [event], now: during) }
      ps = suites.find { |suite| suite.id == 'au_ps_v100' }
      expect(ps.links.last).to eq(label: "Submit to event: #{event.name}", url: '/board/event/submit/?id=au-ps-demo-2026')
      expect(ps.links.count { |link| link[:label].start_with?('Submit to event') }).to eq(1)
      expect(suites.find { |suite| suite.id == 'au_core_v200' }.links.map { |link| link[:label] })
        .not_to include(a_string_starting_with('Submit to event'))
      RB::SessionLink.apply!(suites, enabled: true, events: [event], now: event.ends_at + 1)
      expect(ps.links.map { |link| link[:label] }).to eq(['Give feedback', 'Publish this result'])
    end
  end

  describe 'session ID in links' do
    let(:root) { File.expand_path('../..', __dir__) }

    it 'puts the session ID in the fragment of the board links the banner builds, never in a query' do
      original = ENV.fetch('RESULTS_BOARD_ENABLED', nil)
      ENV['RESULTS_BOARD_ENABLED'] = 'true'
      banner = ERB.new(File.read(File.join(root, 'config/banner.html.erb'))).result
      board = banner[/const attachBoardSession.*?\n  \};/m]
      expect(board).to include('/board/event/submit/?id=${submit[1]}#session=${session}', "'/board/publish/#session=' + session")
      expect(board).not_to match(/[?&]session=/)
    ensure
      ENV['RESULTS_BOARD_ENABLED'] = original
    end

    it 'reads the fragment and removes it before the pages make any request, and ignores ?session=' do
      %w[board.js board-event.js].each do |name|
        script = File.read(File.join(root, 'web/assets/scripts', name))
        reader = script[/const linkedSession = \(\(\) => \{.*?\}\)\(\);/m]
        expect(reader).to include("new URLSearchParams(location.hash.slice(1))", 'history.replaceState(')
        # It runs as the script loads, before the first request the page makes.
        expect(script.index(reader)).to be < script.index('fetch(')
        expect(script.index(reader)).to be < script.index('start();')
        expect(script).not_to include("query.get('session')")
      end
    end
  end

  describe 'demo seed' do
    it 'is idempotent, labelled synthetic and covers the states the board shows' do
      2.times { RB::DemoSeed.new(out: StringIO.new).run }
      store = RB::Store.new
      publishers = store.publishers.all
      expect(publishers.size).to eq(5)
      expect(publishers).to all(include(synthetic: true))
      expect(publishers.map { |row| row[:organisation] }).to all(start_with('Synthetic Vendor '))
      expect(publishers.map { |row| row[:product] }).to all(end_with('(demo)'))
      expect(publishers.map { |row| row[:verification_level] }).to include('organisation_verified', 'endpoint_verified')

      entries = store.entries.all
      expect(entries.map { |row| row[:status] }).to include('published', 'withdrawn', 'superseded')
      expect(entries.map { |row| row[:scope] }).to include('full_suite', 'partial')
      expect(entries.count { |row| row[:expires_at] < Time.now }).to eq(1)
      expect(entries.map { |row| row[:suite_id] }.uniq.size).to be >= 4
      expect(entries.map { |row| row[:session_reference] }).to all(be_nil)
      skips = entries.map { |row| JSON.parse(row[:summary_json])['totals']['required']['skip'] }
      expect(skips.uniq.size).to be > 3

      # Titles are the suite's own.
      summary = JSON.parse(entries.find { |row| row[:suite_id] == 'au_core_v200' }[:summary_json])
      test = board_tests.first
      expect(summary['tests'].find { |row| row['id'] == test.id }['title']).to eq(test.title)
    end

    it 'sets a verification level only to a known value' do
      RB::DemoSeed.new(out: StringIO.new).run
      store = RB::Store.new
      store.set_verification('demo-synthetic-vendor-alpha', 'endpoint_verified')
      expect(store.find_publisher('demo-synthetic-vendor-alpha')[:verification_level]).to eq('endpoint_verified')
      expect { store.set_verification('demo-synthetic-vendor-alpha', 'certified') }.to raise_error(ArgumentError)
      expect { store.set_verification('nobody', 'self_declared') }.to raise_error(RB::Store::NotFound)
    end
  end

  describe 'wording' do
    it 'never uses certification language in its pages, scripts or fixed API text' do
      # The board records that a run happened; it never claims more.
      forbidden = /\b(?:certified|conformant|compliant|approved|accredited)\b/i
      root = File.expand_path('../..', __dir__)
      files = Dir[File.join(root, 'web/board/**/*.html')] + Dir[File.join(root, 'web/assets/scripts/board*.js')] +
              Dir[File.join(root, 'config/board_events/*.yml')]
      expect(files).to include(a_string_ending_with('board-event.js'), a_string_ending_with('au-ps-demo-2026.yml'))
      event = RB::EventConfig.find('au-ps-demo-2026')
      texts = files.map { |file| File.read(file) } + [RB::NOTICE, RB::NOT_RANKED, RB::EVENT_GAME, RB::EXCHANGE_UNSCORED] +
              RB::Presenter.event_rules(event) + RB::Presenter::STATE_TEXT.values + [RB::Presenter::MUST_SUPPORT_LABEL]
      texts.each { |text| expect(text).not_to match(forbidden) }
      expect(RB::NOTICE).to include('not certification or endorsement by HL7 Australia, Sparked or CSIRO')
    end
  end
end
