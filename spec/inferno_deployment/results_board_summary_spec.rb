require_relative 'support/results_board_support'

RSpec.describe InfernoPlatformTemplate::ResultsBoard::SummaryBuilder, :results_board do
  let(:builder) { described_class.new }

  describe 'redaction' do
    let(:middleware) { RB::Middleware.new(->(_env) { [404, {}, ['inner']] }, enabled: true, limiter: board_limiter) }

    it 'never lets session data or the session ID reach the store or any response' do
      tests = board_tests
      session = board_session(outcomes: { tests[0] => 'pass', tests[1] => 'fail', tests[2] => 'skip' })
      # The planted data really is in the session, where Inferno's own API would serve it.
      expect(Inferno::Repositories::Results::Model.where(test_session_id: session.id).all.map(&:values).to_s)
        .to include(BOARD_SECRET)

      preview = board_post(middleware, '/board/api/preview', sessionId: session.id)
      published = board_post(middleware, '/board/api/entries',
                             sessionId: session.id, publisher: declaration, consent: consent)
      expect(preview.status).to eq(200)
      expect(published.status).to eq(201)
      id = JSON.parse(published.body)['id']

      responses = [preview, published] + [
        "/board/api/entries/#{id}", "/board/api/entries/#{id}/summary", '/board/api/boards',
        '/board/api/boards/au_core_v200', "/board/fhir/TestReport/#{id}",
        '/board/fhir/TestReport?testscript=au_core_v200', "/board/badges/#{id}.svg", '/board/api/config'
      ].map { |path| board_get(middleware, path) }
      db = Inferno::Application['db.connection']
      stored = db[RB::Schema::PUBLISHERS].all + db[RB::Schema::ENTRIES].all

      everything = (responses.map(&:body) + responses.map { |response| response.headers.to_a.to_s } + [stored.to_s]).join("\n")
      expect(everything).not_to include(BOARD_SECRET)
      expect(everything).not_to include('ehr.example')
      expect(everything).not_to include('Authorization')
      responses.each { |response| expect(response.body).not_to include(session.id) }

      # Stored once, one way, for trace correlation, and never served.
      row = Inferno::Application['db.connection'][RB::Schema::ENTRIES].first
      expect(row[:session_reference]).to eq(InfernoPlatformTemplate::FeedbackReference.for(session.id))
      responses.each { |response| expect(response.body).not_to include(row[:session_reference]) }
    end

    it 'takes test IDs and titles from suite metadata, not from result rows' do
      tests = board_tests
      summary = builder.from_session(board_session(outcomes: { tests[0] => 'pass' }).id)
      row = summary['tests'].find { |test| test['id'] == tests[0].id }
      expect(row).to include('title' => tests[0].title, 'shortId' => tests[0].short_id, 'outcome' => 'pass')
      expect(row.keys).to contain_exactly('id', 'shortId', 'title', 'groupShortId', 'outcome', 'optional')
      expect(summary['tests'].size).to eq(tests.size)
    end
  end

  describe 'scope and counts' do
    it 'is partial, lists unrun groups and counts skips when required tests have no result' do
      tests = board_tests
      summary = builder.from_session(board_session(outcomes: { tests[0] => 'pass', tests[1] => 'skip',
                                                               tests[2] => 'skip', tests[3] => 'omit' }).id)
      expect(summary['scope']).to eq('partial')
      required = summary['totals']['required']
      expect(required.keys).to eq(%w[pass fail error skip omit not_run])
      expect(required['skip']).to eq(2)
      expect(required['not_run']).to eq(tests.count(&:required?) - 4)
      expect(summary['notRunGroups'].map { |group| group['shortId'] }).to include('1.2', '1.26')
      expect(summary['groups'].first).to include('shortId' => '1.1', 'title' => 'Capability Statement', 'run' => true)
    end

    it 'is full_suite only when every required test has a current result' do
      outcomes = board_tests.to_h { |test| [test, 'pass'] }
      summary = builder.from_session(board_session(outcomes: outcomes).id)
      expect(summary['scope']).to eq('full_suite')
      expect(summary['notRunGroups']).to be_empty
    end

    it 'uses the latest result per test and counts a cancelled test as not run' do
      tests = board_tests
      session = board_session(outcomes: { tests[0] => 'fail', tests[1] => 'cancel' })
      run = Inferno::Repositories::TestRuns.new.create(test_session_id: session.id, test_suite_id: 'au_core_v200',
                                                      status: 'done')
      board_result(session, run, tests[0], 'pass')
      summary = builder.from_session(session.id)
      outcomes = summary['tests'].to_h { |test| [test['id'], test['outcome']] }
      expect(outcomes.values_at(tests[0].id, tests[1].id)).to eq(%w[pass not_run])
    end

    it 'reports top-level groups for a suite with several of them (AU PS)' do
      tests = board_tests('au_ps_v100')
      summary = builder.from_session(board_session(suite_id: 'au_ps_v100', outcomes: { tests[0] => 'pass' }).id)
      expect(summary['groups'].map { |group| group['shortId'] }).to eq(%w[1 2 3 4])
      expect(summary['ig']).to eq('shortName' => 'AU PS', 'package' => 'hl7.fhir.au.ps', 'version' => '1.0.0')
      expect(summary['kit']['name']).to eq('AU PS Test Kit')
    end
  end

  describe 'refusals' do
    it 'refuses a session with no results, an unfinished run, a waiting test or another kit\'s suite' do
      empty = Inferno::Repositories::TestSessions.new.create(test_suite_id: 'au_core_v200')
      expect { builder.from_session(empty.id) }.to raise_error(described_class::NotPublishable, /no test results/)

      running = board_session(run_status: 'running')
      expect { builder.from_session(running.id) }.to raise_error(described_class::NotPublishable, /not finished/)

      waiting = board_session(outcomes: { board_tests.first => 'wait' })
      expect { builder.from_session(waiting.id) }.to raise_error(described_class::NotPublishable, /running or waiting/)

      basic = Inferno::Repositories::TestSessions.new.create(test_suite_id: 'basic')
      expect { builder.from_session(basic.id) }.to raise_error(described_class::NotPublishable, /cannot be published/)

      expect { builder.from_session('nope') }.to raise_error(described_class::NotPublishable, /could not be found/)
    end
  end

  it 'digests canonical JSON, so key order does not change the evidence digest' do
    expect(described_class.digest('b' => 1, 'a' => { 'd' => false, 'c' => [2, 1] }))
      .to eq(Digest::SHA256.hexdigest('{"a":{"c":[2,1],"d":false},"b":1}'))
  end
end
