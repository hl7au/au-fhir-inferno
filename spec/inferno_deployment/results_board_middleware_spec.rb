require_relative 'support/results_board_support'

RSpec.describe InfernoPlatformTemplate::ResultsBoard::Middleware, :results_board do
  let(:inner_app) { ->(_env) { [200, { 'Content-Type' => 'text/plain' }, ['inner app']] } }
  let(:limiter) { board_limiter }
  let(:now) { Time.now }
  let(:clock) { -> { now } }
  let(:middleware) { described_class.new(inner_app, enabled: true, limiter: limiter, clock: clock) }
  let(:session) { board_session }

  # publish(consent: nil) overrides one field; publish({}, origin: 'x') sets the origin.
  def publish(payload = nil, origin: ResultsBoardSupport::ORIGIN, **fields)
    board_post(middleware, '/board/api/entries',
               { sessionId: session.id, publisher: declaration, consent: consent }.merge(payload || fields),
               origin: origin)
  end

  def withdraw(id, token, origin: ResultsBoardSupport::ORIGIN)
    Rack::MockRequest.new(middleware).request('DELETE', "/board/api/entries/#{id}",
                                              'HTTP_ORIGIN' => origin, 'HTTP_AUTHORIZATION' => "Bearer #{token}")
  end

  def body(response)
    JSON.parse(response.body)
  end

  describe 'feature flag' do
    it 'passes every request through, its own routes included, when the board is not enabled' do
      off = described_class.new(inner_app, enabled: false, limiter: limiter)
      ['/board/api/config', '/board/api/boards', '/board/badges/abc.svg', '/board/fhir/metadata'].each do |path|
        expect(board_get(off, path).body).to eq('inner app')
      end
      expect(board_post(off, '/board/api/entries', sessionId: session.id).body).to eq('inner app')
      expect(RB::Store.new.entries.count).to eq(0)
    end

    it 'leaves paths outside its prefixes, including the board pages, to the next app' do
      ['/board/', '/board/entry/', '/feedback/api/config', '/suites/api/test_sessions/x'].each do |path|
        expect(board_get(middleware, path).body).to eq('inner app')
      end
    end

    it 'reports the notice and the kill switch on the config endpoint' do
      config = body(board_get(middleware, '/board/api/config'))
      expect(config).to include('enabled' => true, 'paused' => false, 'notice' => RB::NOTICE)
      allow(limiter).to receive(:disabled?).and_raise(RedisClient::CannotConnectError)
      expect(body(board_get(middleware, '/board/api/config'))['paused']).to be(true)
    end
  end

  describe 'session ownership seam' do
    it 'asks SessionOwnership on preview and publish, and a false answer is a 403 with nothing stored' do
      expect(RB::SessionOwnership).to receive(:owner?)
        .with(an_instance_of(Rack::Request), session.id).twice.and_return(false)
      preview = board_post(middleware, '/board/api/preview', sessionId: session.id)
      expect(preview.status).to eq(403)
      expect(publish.status).to eq(403)
      expect(RB::Store.new.entries.count).to eq(0)
      expect(RB::Store.new.publishers.count).to eq(0)
    end

    it 'lets a session that exists publish under the interim implementation' do
      expect(RB::SessionOwnership.owner?(nil, session.id)).to be(true)
      expect(RB::SessionOwnership.owner?(nil, 'missing1A')).to be(false)
      expect(publish.status).to eq(201)
    end

    it 'defers to the #248 SessionAccess contract when the image carries it' do
      request = Object.new
      contract = Module.new { def self.owner?(_request, _session_id) = raise('unstubbed') }
      stub_const('InfernoPlatformTemplate::SessionAccess', contract)

      allow(contract).to receive(:owner?).with(request, session.id).and_return(false)
      expect(RB::SessionOwnership.owner?(request, session.id)).to be(false)

      allow(contract).to receive(:owner?).with(request, session.id).and_return(true)
      expect(RB::SessionOwnership.owner?(request, session.id)).to be(true)

      expect(contract).not_to receive(:owner?).with(request, 'missing1A')
      expect(RB::SessionOwnership.owner?(request, 'missing1A')).to be(false)
    end
  end

  describe 'write posture' do
    it 'requires the same origin, JSON and a capped body' do
      expect(publish({}, origin: 'https://elsewhere.example').status).to eq(403)
      plain = Rack::MockRequest.new(middleware).post('/board/api/entries', 'CONTENT_TYPE' => 'text/plain',
                                                                            'HTTP_ORIGIN' => ResultsBoardSupport::ORIGIN, input: '{}')
      expect(plain.status).to eq(415)
      expect(publish(padding: 'x' * 5000).status).to eq(413)
    end

    it 'answers 503 while paused, 429 when limited and 503 when Redis fails, before reading the session' do
      expect(RB::SessionOwnership).not_to receive(:owner?)
      allow(limiter).to receive_messages(admit_publish: :disabled, admit_preview: :disabled)
      expect(publish.status).to eq(503)
      expect(board_post(middleware, '/board/api/preview', sessionId: session.id).status).to eq(503)
      allow(limiter).to receive(:admit_publish).and_return(:source_limited)
      expect(publish.status).to eq(429)
      allow(limiter).to receive(:admit_publish).and_raise(RedisClient::CannotConnectError)
      expect(publish.status).to eq(503)
    end

    it 'fails closed on an unexpected error and logs only its class' do
      allow(RB::SessionOwnership).to receive(:owner?).and_raise(RuntimeError, "boom #{session.id}")
      # spec_helper sets $VERBOSE = nil, which silences Kernel#warn, so assert the call.
      expect(middleware).to receive(:warn).with('Results board request failed: RuntimeError')
      expect(publish.status).to eq(500)
    end

    it 'refuses to publish what the builder will not summarise' do
      empty = Inferno::Repositories::TestSessions.new.create(test_suite_id: 'au_core_v200')
      response = publish(sessionId: empty.id)
      expect(response.status).to eq(422)
      expect(body(response)['error']).to match(/no test results/)
    end
  end

  describe 'consent and declared names' do
    it 'requires every consent to be exactly true' do
      %i[publicDisplay notCertification testDataOnly].each do |key|
        expect(publish(consent: consent.merge(key => false)).status).to eq(422)
        expect(publish(consent: consent.merge(key => 'true')).status).to eq(422)
      end
      expect(publish(consent: nil).status).to eq(422)
    end

    it 'refuses URLs, session links, the session ID, claims and overlong names' do
      [
        { organisation: 'https://vendor.example' }, { organisation: 'www.vendor' }, { product: 'vendor.com.au' },
        { product: "See /suites/au_core_v200/#{session.id}" }, { product: "Run #{session.id}" },
        { organisation: 'Certified Vendor' }, { product: 'Compliant EMR' }, { organisation: 'x' * 101 },
        { organisation: 'Vendor <script>' }, { product: '' }, { organisation: 'A' }, { productVersion: '1.0; drop' }
      ].each do |bad|
        expect(publish(publisher: declaration(**bad)).status).to eq(422), "accepted #{bad}"
      end
      expect(publish(publisher: 'Vendor').status).to eq(422)
    end

    it 'catches claims joined by underscores or digits, hidden by lookalike letters or compatibility forms' do
      ['HL7_AU_Certified Vendor', 'AU_Core_compliant Systems', 'ISO9001accredited Health', "HL7 AU \u0421ertified",
       "Synthetic \u0391pproved Vendor", "\uFF23\uFF45\uFF52\uFF54\uFF49\uFF46\uFF49\uFF45\uFF44 Vendor"].each do |name|
        expect(publish(publisher: declaration(organisation: name)).status).to eq(422), "accepted #{name}"
      end
      expect(RB::Store.new.publishers.count).to eq(0)
      accented = body(publish(publisher: declaration(organisation: "Soci\u00e9t\u00e9 M\u00e9dicale Synth\u00e9tique")))
      expect(accented['entry']['publisher']['organisation']).to eq("Soci\u00e9t\u00e9 M\u00e9dicale Synth\u00e9tique")
    end

    it 'strips control and format characters from accepted names' do
      response = publish(publisher: declaration(organisation: "Synthetic‮ Vendor​\tTest",
                                                product: "Test\u0000 EMR (demo)"))
      expect(response.status).to eq(201)
      publisher = body(response)['entry']['publisher']
      expect(publisher).to include('organisation' => 'Synthetic Vendor Test', 'product' => 'Test EMR (demo)',
                                   'verificationLevel' => 'self_declared', 'synthetic' => false)
    end
  end

  describe 'publishing, superseding and withdrawing' do
    it 'returns the management token once and supersedes the live entry on republish' do
      first = body(publish)
      token = first['managementToken']
      expect(token).to match(/\A[A-Za-z0-9_-]{43}\z/)
      expect(first).to include('url' => "http://example.org/board/entry/?id=#{first['id']}",
                               'badgeUrl' => "http://example.org/board/badges/#{first['id']}.svg")
      expect(first['snippets']['markdown']).to eq(
        "![#{first['entry']['tested']} (AU Inferno results board entry)](#{first['badgeUrl']})"
          .then { |image| "[#{image}](#{first['url']})" }
      )
      expect(first['snippets']['html']).to start_with(%(<a href="#{first['url']}"><img src="#{first['badgeUrl']}"))
      stored = RB::Store.new.publishers.first
      expect(stored[:token_digest]).to eq(Digest::SHA256.hexdigest(token))
      expect(stored.values.map(&:to_s)).not_to include(token)

      wrong = publish(publisherSlug: first['publisherSlug'], managementToken: 'A' * 43, publisher: nil)
      expect(wrong.status).to eq(403)

      second = body(publish(publisherSlug: first['publisherSlug'], managementToken: token,
                            publisher: { productVersion: '2.0' }))
      expect(second).not_to have_key('managementToken')
      expect(second['entry']['publisher']['productVersion']).to eq('2.0')
      expect(body(board_get(middleware, "/board/api/entries/#{first['id']}"))).to include('status' => 'superseded',
                                                                                         'state' => 'superseded')
      board = body(board_get(middleware, '/board/api/boards/au_core_v200'))
      expect(board['entries'].map { |entry| entry['id'] }).to eq([second['id']])
      expect(RB::Store.new.entries.count).to eq(2)
    end

    it 'gives a name pair to its first publisher: a new publisher under it gets 409, the owner publishes with its token' do
      first = body(publish)
      again = publish(publisher: declaration(organisation: ' synthetic  VENDOR test', product: 'TEST EMR (DEMO)'))
      expect(again.status).to eq(409)
      expect(body(again)['error']).to match(/already on the board.*publisher reference and management token/)
      expect(RB::Store.new.publishers.count).to eq(1)
      owner = publish(publisherSlug: first['publisherSlug'], managementToken: first['managementToken'], publisher: nil)
      expect(owner.status).to eq(201)
      board = body(board_get(middleware, '/board/api/boards/au_core_v200'))
      expect(board['entries'].map { |entry| entry['publisher']['organisation'] }).to eq(['Synthetic Vendor Test'])
    end

    it 'holds the name pair in the database when the application check is bypassed' do
      publish
      store = RB::Store.new
      row = store.publishers.first.except(:id).merge(slug: 'another-slug', token_digest: 'x' * 64)
      expect { store.publishers.insert(row) }.to raise_error(Sequel::UniqueConstraintViolation)
    end

    it 'keeps one live entry per publisher and suite even without the application check' do
      first = body(publish)
      publisher_id = RB::Store.new.publishers.first[:id]
      row = RB::Store.new.entries.first.except(:id).merge(public_id: 'X' * 22)
      expect { RB::Store.new.entries.insert(row) }.to raise_error(Sequel::UniqueConstraintViolation)
      expect(RB::Store.new.entries.where(publisher_id: publisher_id).count).to eq(1)
      expect(first['id']).to match(/\A[A-Za-z0-9]{22}\z/)
    end

    it 'withdraws with the management token from the same origin' do
      published = body(publish)
      id = published['id']
      expect(withdraw(id, 'B' * 43).status).to eq(403)
      expect(withdraw(id, published['managementToken'], origin: 'https://elsewhere.example').status).to eq(403)
      expect(Rack::MockRequest.new(middleware).request('DELETE', "/board/api/entries/#{id}",
                                                       'HTTP_ORIGIN' => ResultsBoardSupport::ORIGIN).status).to eq(401)
      expect(withdraw('Z' * 22, published['managementToken']).status).to eq(404)

      response = withdraw(id, published['managementToken'])
      expect(response.status).to eq(200)
      expect(body(response)['status']).to eq('withdrawn')
      expect(board_get(middleware, "/board/badges/#{id}.svg").body).to include('withdrawn')
      expect(body(board_get(middleware, '/board/api/boards'))['boards']).to be_empty
    end

    it 'answers every read of a withdrawn entry with its id, status and date only' do
      published = body(publish)
      id = published['id']
      withdraw(id, published['managementToken'])

      entry = board_get(middleware, "/board/api/entries/#{id}")
      expect(entry.status).to eq(200)
      expect(body(entry).keys).to contain_exactly('id', 'status', 'statusChangedAt')
      expect(body(entry)).to include('id' => id, 'status' => 'withdrawn')
      summary = board_get(middleware, "/board/api/entries/#{id}/summary")
      expect([summary.status, body(summary).keys.sort]).to eq([410, %w[id status statusChangedAt]])
      report = board_get(middleware, "/board/fhir/TestReport/#{id}")
      expect([report.status, body(report)['resourceType']]).to eq([410, 'OperationOutcome'])
      search = body(board_get(middleware, '/board/fhir/TestReport?testscript=au_core_v200'))
      expect(search['total']).to eq(0)
      expect(body(board_get(middleware, '/board/api/boards/au_core_v200'))['entries']).to be_empty
      badge = board_get(middleware, "/board/badges/#{id}.svg").body

      everything = [entry, summary, report].map(&:body).join + badge + search.to_s
      expect(everything).not_to include('Synthetic Vendor Test')
      expect(everything).not_to include('Test EMR')
      expect(everything).not_to include(board_tests.first.id.to_s)
      expect(everything).not_to include(RB::Store.new.entries.first[:evidence_digest])
    end

    it 'keeps a superseded entry readable by id with its content, off the board and with no link to its successor' do
      first = body(publish)
      second = body(publish(publisherSlug: first['publisherSlug'], managementToken: first['managementToken'], publisher: nil))
      entry = body(board_get(middleware, "/board/api/entries/#{first['id']}"))
      expect(entry).to include('status' => 'superseded', 'state' => 'superseded')
      expect(entry['tests']).not_to be_empty
      expect(entry.to_s).not_to include(second['id'])
    end

    it 'flags an entry expired, keeps it readable and drops it from the board' do
      id = body(publish)['id']
      expires = Time.iso8601(body(board_get(middleware, "/board/api/entries/#{id}"))['expiresAt'])
      expect(expires).to be_within(2 * 86_400).of(Time.now + (365 * 86_400))

      later = described_class.new(inner_app, enabled: true, limiter: limiter, clock: -> { expires + 1 })
      entry = body(board_get(later, "/board/api/entries/#{id}"))
      expect(entry).to include('expired' => true, 'state' => 'expired', 'status' => 'published')
      expect(body(board_get(later, '/board/api/boards/au_core_v200'))['entries']).to be_empty
      expect(board_get(later, "/board/badges/#{id}.svg").body).to include('expired')
    end
  end

  describe 'absolute URLs and the same-origin check' do
    it 'builds URLs from the configured origin, else the Host header, and never from X-Forwarded-Host' do
      forwarded = lambda do |app|
        Rack::MockRequest.new(app).post('/board/api/entries', 'CONTENT_TYPE' => 'application/json',
                                                              'HTTP_ORIGIN' => ResultsBoardSupport::ORIGIN,
                                                              'HTTP_X_FORWARDED_HOST' => 'evil.example',
                                                              input: JSON.generate(sessionId: session.id, publisher: declaration,
                                                                                   consent: consent))
      end
      published = forwarded.call(middleware)
      expect(published.status).to eq(201)
      expect(published.body).not_to include('evil.example')
      id = body(published)['id']
      expect(body(published)['url']).to eq("http://example.org/board/entry/?id=#{id}")

      configured = described_class.new(inner_app, enabled: true, limiter: limiter, clock: clock,
                                                  public_origin: 'https://inferno.example.org')
      entry = Rack::MockRequest.new(configured).get("/board/api/entries/#{id}", 'HTTP_X_FORWARDED_HOST' => 'evil.example')
      expect(body(entry)['url']).to eq("https://inferno.example.org/board/entry/?id=#{id}")
      expect(entry.body).not_to include('evil.example')
    end

    it 'refuses a write whose Origin matches only a forged X-Forwarded-Host' do
      response = Rack::MockRequest.new(middleware).post('/board/api/entries', 'CONTENT_TYPE' => 'application/json',
                                                                              'HTTP_ORIGIN' => 'http://evil.example',
                                                                              'HTTP_X_FORWARDED_HOST' => 'evil.example',
                                                                              input: JSON.generate(sessionId: session.id))
      expect(response.status).to eq(403)
    end
  end

  describe 'boards' do
    before do
      RB::DemoSeed.new(out: StringIO.new).run
    end

    it 'orders entries alphabetically and carries no rank, score or position' do
      board = body(board_get(middleware, '/board/api/boards/au_core_v200'))
      organisations = board['entries'].map { |entry| entry['publisher']['organisation'] }
      expect(organisations).to eq(organisations.sort_by(&:downcase))
      expect(organisations).to eq(['Synthetic Vendor Alpha', 'Synthetic Vendor Delta'])
      expect(board['notRanked']).to eq(RB::NOT_RANKED)
      keys = all_keys(board) + all_keys(body(board_get(middleware, '/board/api/boards')))
      # notRanked is the visible line explaining why there is no ranking.
      expect(keys.grep(/rank|score|position|percent/i)).to eq(['notRanked'])
      expect(board['entries'].first['totals']['required'].keys).to contain_exactly(*%w[pass fail error skip omit not_run])
    end

    it 'lists the suites with live entries, and skips expired and withdrawn ones' do
      boards = body(board_get(middleware, '/board/api/boards'))['boards']
      expect(boards.map { |board| board['suiteId'] })
        .to contain_exactly('au_core_v200', 'au_core_v300_preview1', 'au_ps_v100', 'au_ps_v110_draft')
      expect(boards.find { |board| board['suiteId'] == 'au_core_v200' }).to include('igVersion' => '2.0.0', 'entryCount' => 2)
      expect(body(board_get(middleware, '/board/api/boards/au_core_v100'))['entries']).to be_empty
    end

    it 'serves the stored summary byte for byte, so its SHA-256 is the evidence digest' do
      id = body(board_get(middleware, '/board/api/boards/au_ps_v100'))['entries'].first['id']
      entry = body(board_get(middleware, "/board/api/entries/#{id}"))
      expect(Digest::SHA256.hexdigest(board_get(middleware, "/board/api/entries/#{id}/summary").body))
        .to eq(entry['evidenceDigest'])
      expect(entry['notice']).to eq(RB::NOTICE)
      expect(entry['publisher']['synthetic']).to be(true)
    end
  end

  describe 'FHIR' do
    it 'serves an entry as a TestReport with honest result mapping' do
      tests = board_tests
      outcomes = tests.to_h { |test| [test, 'pass'] }.merge(tests[0] => 'skip', tests[1] => 'omit')
      own = board_session(outcomes: outcomes)
      id = body(publish(sessionId: own.id))['id']
      response = board_get(middleware, "/board/fhir/TestReport/#{id}")
      expect(response.headers['Content-Type']).to eq('application/fhir+json')
      report = body(response)
      expect(report).to include('resourceType' => 'TestReport', 'id' => id, 'status' => 'completed',
                                'tester' => 'Synthetic Vendor Test')
      expect(report).not_to have_key('score')
      # A required skip means the run is not a pass.
      expect(report['result']).to eq('pending')
      expect(report['testScript']['identifier']['value']).to eq("au_core_v200|#{board_suite.version}")
      expect(report['participant'].map { |participant| participant['type'] }).to eq(%w[test-engine server])
      expect(report['test'].size).to eq(tests.size)
      expect(report['test'][0]['action'][0]['assert']['result']).to eq('skip')
      expect(report['test'][1]['action'][0]['assert']['result']).to eq('skip')
      expect(report['test'][1]['extension'][0]).to eq('url' => "#{RB::FhirMapper::EXT}/inferno-outcome", 'valueCode' => 'omit')
      expect(report['test'][2]['action'][0]['assert']['result']).to eq('pass')
      digest = report['extension'].find { |extension| extension['url'].end_with?('/evidence-digest') }
      expect(digest['valueString']).to match(/\Asha256:\h{64}\z/)
      expect(report['extension'].map { |extension| extension['url'] }).to all(start_with(RB::FhirMapper::BASE_URL))
    end

    it 'maps pass and fail' do
      all_pass = board_session(outcomes: board_tests.to_h { |test| [test, 'pass'] })
      expect(body(board_get(middleware, "/board/fhir/TestReport/#{body(publish(sessionId: all_pass.id))['id']}"))['result'])
        .to eq('pass')
      one_fail = board_session(outcomes: { board_tests.first => 'fail' })
      failing = publish(sessionId: one_fail.id, publisher: declaration(organisation: 'Synthetic Vendor Failing'))
      expect(body(board_get(middleware, "/board/fhir/TestReport/#{body(failing)['id']}"))['result'])
        .to eq('fail')
    end

    it 'searches by testscript, describes itself and returns OperationOutcome errors' do
      id = body(publish)['id']
      bundle = body(board_get(middleware, '/board/fhir/TestReport?testscript=au_core_v200'))
      expect(bundle).to include('resourceType' => 'Bundle', 'type' => 'searchset', 'total' => 1)
      expect(bundle['entry'][0]).to include('fullUrl' => "http://example.org/board/fhir/TestReport/#{id}",
                                            'search' => { 'mode' => 'match' })
      expect(body(board_get(middleware, '/board/fhir/TestReport?testscript=au_ps_v100'))['total']).to eq(0)
      expect(board_get(middleware, '/board/fhir/TestReport').status).to eq(400)
      metadata = body(board_get(middleware, '/board/fhir/metadata'))
      expect(metadata).to include('resourceType' => 'CapabilityStatement', 'fhirVersion' => '4.0.1')
      expect(metadata['rest'][0]['resource'][0]['type']).to eq('TestReport')
      missing = board_get(middleware, "/board/fhir/TestReport/#{'Q' * 22}")
      expect([missing.status, body(missing)['resourceType']]).to eq([404, 'OperationOutcome'])
    end
  end
end
