require_relative 'support/results_board_event_support'
require 'tmpdir'

# Practice resets, the static archive, moderation and the demo event seed.
RSpec.describe InfernoPlatformTemplate::ResultsBoard::Store, :results_board do
  let(:ends) { Time.now + (3 * 86_400) }
  let(:event) do
    event_config(practice_ends: ends.iso8601, starts_at: (ends + 3600).iso8601, ends_at: (ends + 86_400).iso8601)
  end

  def store_at(time)
    described_class.new(clock: -> { time })
  end

  def practice_data(store, time, organisation: 'Team Reset (synthetic)')
    team, = store.create_team(event_id: event.id, organisation: organisation, product: 'P', listed: true,
                              registered_at: time)
    summary = { 'suite' => { 'id' => 'au_ps_v100', 'title' => 'AU PS 1.0.0 Test Suite' }, 'ig' => {}, 'kit' => {} }
    attempt = store.record_attempt(event_id: event.id, team_id: team[:id], practice: true, submitted_at: time,
                                   result: { 'state' => 'scored', 'path' => 'pasted', 'score' => 10, 'breakdown' => {} },
                                   summary: summary)
    document = store.share_document(event_id: event.id, team_id: team[:id], attempt_id: attempt[:id], practice: true,
                                    content_json: JSON.generate(test_document), sections: {}, shared_at: time)
    store.create_report(event_id: event.id, document_id: document[:id], team_id: team[:id], practice: true,
                        outcome: 'loaded', note: nil, created_at: time)
    team
  end

  describe 'practice resets' do
    it 'refuses at and after practice_ends however it is called, and leaves the data alone' do
      before = ends - 7200
      practice_data(store_at(before), before)
      [ends, ends + 1, ends + (30 * 86_400)].each do |time|
        expect { store_at(time).practice_reset!(event, now: time) }.to raise_error(described_class::PracticeOver)
        expect(store_at(time).practice_reset_if_due(event, now: time)).to be(false)
      end
      # A caller cannot get past the guard by passing an earlier time: the store's own clock is checked too.
      expect { store_at(ends + 1).practice_reset!(event, now: before) }.to raise_error(described_class::PracticeOver)
      expect { described_class.new.practice_reset!(event_config) }.to raise_error(described_class::PracticeOver)
      expect(described_class.new.attempts.count).to eq(1)
      expect(described_class.new.documents.count).to eq(1)
      expect(described_class.new.reports.count).to eq(1)
    end

    it 'wipes practice attempts, documents and reports once per daily boundary, keeping teams and tokens' do
      first_seen = ends - (2 * 86_400) - 7200
      store = store_at(first_seen)
      store.ensure_event_state(event.id, now: first_seen)
      team = practice_data(store, first_seen)
      expect(store.practice_reset_if_due(event, now: first_seen)).to be(false)

      after_boundary = ends - (2 * 86_400) + 60
      later = store_at(after_boundary)
      expect(later.practice_reset_if_due(event, now: after_boundary)).to be(true)
      expect([later.attempts.count, later.documents.count, later.reports.count]).to eq([0, 0, 0])
      expect(later.teams.count).to eq(1)
      expect(later.find_team(team[:id])[:token_digest]).to eq(team[:token_digest])
      # A second process seeing the same boundary does not wipe again.
      practice_data(later, after_boundary, organisation: 'Team Reset Again (synthetic)')
      expect(store_at(after_boundary + 5).practice_reset_if_due(event, now: after_boundary + 5)).to be(false)
      expect(later.attempts.count).to eq(1)
      expect { later.practice_reset!(event, now: after_boundary + 5, boundary: ends - (2 * 86_400)) }
        .not_to(change { later.attempts.count })
    end

    it 'runs lazily on the first event request after the boundary' do
      first_seen = ends - 86_400 - 600
      store_at(first_seen).ensure_event_state(event.id, now: first_seen)
      practice_data(store_at(first_seen), first_seen)
      app = event_middleware(event, clock: -> { ends - 86_400 + 1 })
      expect(body = JSON.parse(event_get(app, '/board/api/events/test-event').body)).to include('state' => 'practice')
      expect(body['practice']).to be(true)
      expect(described_class.new.attempts.count).to eq(0)
    end

    it 'treats a request at the practice boundary as nothing to do, not an error' do
      store_at(ends - (2 * 86_400)).ensure_event_state(event.id, now: ends - (2 * 86_400))
      # The request's clock is a moment before practice_ends; the store's own clock is at it.
      app = RB::Middleware.new(->(_env) { [404, {}, []] }, enabled: true, limiter: board_limiter(admit_event: :ok),
                                                          clock: -> { ends - 1 }, events: events_hash(event),
                                                          store: store_at(ends))
      response = event_get(app, '/board/api/events/test-event/leaderboard')
      expect(response.status).to eq(200)
      expect { store_at(ends).practice_reset!(event, now: ends - 1) }.to raise_error(described_class::PracticeOver)
    end

    it 'never touches attempts made outside practice' do
      before = ends - 7200
      store = store_at(before)
      practice_data(store, before)
      store.attempts.update(practice: false)
      store.documents.update(practice: false)
      store.reports.update(practice: false)
      store.practice_reset!(event, now: before)
      expect([store.attempts.count, store.documents.count, store.reports.count]).to eq([1, 1, 1])
    end
  end

  describe 'demo event, archive and moderation' do
    let(:demo) { RB::EventConfig.find('au-ps-demo-2026') }
    let(:during) { demo.starts_at + (5 * 86_400) }

    def seed
      RB::EventSeed.new(event: demo, now: during, out: StringIO.new).run
    end

    it 'seeds six labelled synthetic teams idempotently, with every attempt state and computed scores' do
      2.times { seed }
      store = described_class.new
      teams = store.event_teams(demo.id)
      expect(teams.size).to eq(6)
      expect(teams.map { |team| team[:organisation] }).to all(end_with('(synthetic)'))
      expect(teams).to all(include(synthetic: true))
      expect(teams.count { |team| !team[:listed] }).to eq(1)
      expect(store.attempts.select_map(:state).uniq).to contain_exactly('scored', 'failed', 'unscored_retry')
      expect(store.attempts.select_map(:path).uniq).to contain_exactly('generated', 'retrieved', 'pasted')
      expect(store.documents.where(status: 'shared').count).to eq(4)
      expect(store.reports.exclude(screenshot: nil).count).to eq(4)

      standings = store.standings(demo.id, practice: false)
      ranked = standings.select { |row| row[:rank] && row[:team][:listed] }
      expect(ranked.first[:best][:path]).to eq('generated')
      scores = ranked.map { |row| row[:best][:score] }
      expect(scores.tally.values.max).to be >= 2
      tied = ranked.group_by { |row| row[:best][:score] }.values.find { |rows| rows.size > 1 }
      expect(tied.map { |row| row[:best][:submitted_at] }).to eq(tied.map { |row| row[:best][:submitted_at] }.sort)
      waratah = standings.find { |row| row[:team][:organisation].start_with?('Team Waratah') }
      expect(waratah[:latest][:state]).to eq('unscored_retry')
      expect(waratah[:best][:score]).to be > 0

      # Seeded scores are the scorer's: rescoring each shared document reproduces its section points.
      store.documents.all.each do |document|
        attempt = store.attempts.where(id: document[:attempt_id]).first
        expected = RB::EventScoring.sections_breakdown(JSON.parse(document[:content_json]), demo.points,
                                                       RB::EventScoring.section_names)['points']
        expect(JSON.parse(attempt[:breakdown_json])['sections']['points']).to eq(expected)
      end
      shot = store.reports.exclude(screenshot: nil).first[:screenshot].to_s.b
      expect(RB::Screenshot.content_type!(shot)).to eq('image/png')
    end

    it 'writes a static archive with no token digests, session references or write paths' do
      seed
      store = described_class.new
      store.attempts.update(session_reference: 'sessionref-marker-123')
      Dir.mktmpdir do |dir|
        files = RB::EventArchive.new(event: demo, out_dir: dir, now: during).write
        expect(files).to include('index.html', 'leaderboard.json', 'exchange.json', 'reports.json', 'event.json')
        expect(files.grep(%r{\Adocuments/}).size).to eq(4)
        expect(files.grep(%r{\Ascreenshots/.+\.png\z}).size).to eq(4)
        everything = Dir[File.join(dir, '**', '*')].select { |path| File.file?(path) }.map { |path| File.binread(path) }.join
        store.teams.select_map(:token_digest).each { |digest| expect(everything).not_to include(digest) }
        store.publishers.select_map(:token_digest).each { |digest| expect(everything).not_to include(digest) }
        expect(everything).not_to include('sessionref-marker-123')
        expect(everything).not_to include('Team Bottlebrush')
        index = File.read(File.join(dir, 'index.html'))
        expect(index).not_to match(/<script|<form|fetch\(|\/board\/api\//)
        expect(index).to include(CGI.escapeHTML(RB::EVENT_GAME), 'Team Banksia (synthetic)', 'screenshots/')
        leaderboard = JSON.parse(File.read(File.join(dir, 'leaderboard.json')))
        expect(leaderboard['teams'].first['rank']).to eq(1)
        exchange = JSON.parse(File.read(File.join(dir, 'exchange.json')))
        expect(exchange['documents'].map { |doc| doc['bundleUrl'] }).to all(start_with('documents/'))
      end
    end

    it 'removes a report or a document with its reports as a moderator' do
      seed
      store = described_class.new
      report = store.reports.first
      expect(store.remove_report!(report[:public_id])).to be(true)
      expect(store.remove_report!(report[:public_id])).to be(false)
      document = store.documents.where(id: store.reports.first[:document_id]).first
      count = store.reports.where(document_id: document[:id]).count
      expect(count).to be >= 1
      expect(store.remove_document!(document[:public_id])).to be(true)
      expect(store.reports.where(document_id: document[:id]).count).to eq(0)
      expect(store.remove_document!(document[:public_id])).to be(false)
    end

    it 'leaves the standing boards unranked and without scores, and keeps teams off them' do
      RB::DemoSeed.new(out: StringIO.new).run
      seed
      app = event_middleware(demo, clock: -> { during })
      responses = ['/board/api/boards', '/board/api/boards/au_ps_v100', '/board/api/boards/au_ps_v110_draft']
                  .map { |path| JSON.parse(event_get(app, path).body) }
      keys = responses.flat_map { |response| all_keys(response) }
      expect(keys.grep(/rank|score|position|percent|points/i)).to all(eq('notRanked'))
      organisations = responses.flat_map { |response| Array(response['entries']).map { |entry| entry['publisher']['organisation'] } }
      expect(organisations).not_to include(a_string_starting_with('Team '))
    end
  end
end
