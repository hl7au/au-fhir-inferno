require_relative 'support/results_board_event_support'

RSpec.describe InfernoPlatformTemplate::ResultsBoard::EventApi, :results_board do
  let(:event) { event_config }
  let(:app) { event_middleware(event) }
  let(:base) { '/board/api/events/test-event' }

  def body(response)
    JSON.parse(response.body)
  end

  def submit(session, token, share: false, synthetic: false, origin: ResultsBoardSupport::ORIGIN, target: app)
    event_post(target, "#{base}/submissions",
               { sessionId: session.id, shareDocument: share, syntheticDataOnly: synthetic }, token: token, origin: origin)
  end

  def registered(organisation = 'Team Test (synthetic)', listed: true)
    register_team(app, organisation: organisation, listed: listed)['teamToken']
  end

  describe 'registration' do
    it 'returns the team token once and stores only its SHA-256' do
      result = register_team(app)
      expect(result['status']).to eq(201)
      token = result['teamToken']
      expect(token).to match(/\A[A-Za-z0-9_-]{43}\z/)
      expect(result['team']).to include('name' => 'Team Test (synthetic)', 'listed' => true)
      expect(every_board_row.to_s).not_to include(token)
      expect(RB::Store.new.teams.first[:token_digest]).to eq(Digest::SHA256.hexdigest(token))
      own = body(event_get(app, "#{base}/team", token: token))
      expect(own.to_s).not_to include(token)
      expect(own['team']['name']).to eq('Team Test (synthetic)')
    end

    it 'needs the registration code from the environment when the event requires one, and fails closed without it' do
      coded = event_config(registration: { 'code_required' => true, 'code_env' => 'BOARD_SPEC_EVENT_CODE' })
      coded_app = event_middleware(coded)
      ENV.delete('BOARD_SPEC_EVENT_CODE')
      expect(register_team(coded_app, registrationCode: 'anything')['status']).to eq(403)
      ENV['BOARD_SPEC_EVENT_CODE'] = 'connectathon-2026'
      expect(register_team(coded_app)['status']).to eq(403)
      expect(register_team(coded_app, registrationCode: 'wrong')['status']).to eq(403)
      expect(register_team(coded_app, registrationCode: 'connectathon-2026')['status']).to eq(201)
      expect(body(event_get(coded_app, base))).to include('registrationCodeRequired' => true)
      expect(event_get(coded_app, base).body).not_to include('connectathon-2026')
    ensure
      ENV.delete('BOARD_SPEC_EVENT_CODE')
    end

    it 'requires consent, an explicit listing choice, clean names and the same origin' do
      expect(register_team(app, consent: { notCertification: true })['status']).to eq(422)
      expect(register_team(app, listed: 'yes')['status']).to eq(422)
      expect(register_team(app, organisation: 'Certified Vendor')['status']).to eq(422)
      expect(register_team(app, organisation: "Team \u0421ertified (synthetic)")['status']).to eq(422)
      expect(register_team(app, organisation: 'Team_Endorsed (synthetic)')['status']).to eq(422)
      expect(register_team(app, organisation: 'https://vendor.example')['status']).to eq(422)
      response = event_post(app, "#{base}/teams", { organisation: 'Team X', product: 'P', listed: true,
                                                    consent: { notCertification: true, testDataOnly: true } },
                            origin: 'https://elsewhere.example')
      expect(response.status).to eq(403)
    end

    it 'gives a team name to the first team that registers it in an event, compared folded' do
      expect(register_team(app, organisation: 'Team Owner (synthetic)')['status']).to eq(201)
      taken = register_team(app, organisation: "  team   OWNER (Synthetic) ")
      expect(taken['status']).to eq(409)
      expect(taken['error']).to match(/already registered in this event/)
      expect(register_team(app, organisation: 'Team Owner (synthetic)', product: 'Other Viewer (demo)')['status']).to eq(201)
      other = event_middleware(event_config(id: 'other-event'))
      expect(register_team(other, 'other-event', organisation: 'Team Owner (synthetic)')['status']).to eq(201)
    end

    it 'lets a team change its listing with its token' do
      token = registered
      response = event_post(app, "#{base}/team", { listed: false }, token: token)
      expect(body(response)['team']['listed']).to be(false)
      expect(event_post(app, "#{base}/team", { listed: false }, token: 'A' * 43).status).to eq(403)
    end
  end

  describe 'submissions' do
    it 'scores a generated-path session and records the attempt with versions and the summary digest' do
      token = registered
      response = submit(event_session(body: JSON.generate(test_document(sections: 4))), token)
      expect(response.status).to eq(201)
      attempt = body(response)['attempt']
      expect(attempt).to include('state' => 'scored', 'path' => 'generated', 'practice' => false)
      expect(attempt['breakdown']).to include('base' => 60)
      expect(attempt['breakdown']['sections']).to include('count' => 4, 'points' => 40)
      expect(attempt['breakdown']['mustSupport']).to include('total' => 17, 'measure' => 'kit_tests')
      expect(attempt['score']).to eq(attempt['breakdown']['total'])
      expect(attempt['kit']['name']).to eq('AU PS Test Kit')
      expect(attempt['evidenceDigest']).to match(/\A\h{64}\z/)
      expect(body(response)['standing']).to include('rank' => 1, 'score' => attempt['score'])
      expect(RB::Store.new.attempts.count).to eq(1)
    end

    it 'checks the session owner, and a false answer stores nothing' do
      token = registered
      session = event_session
      expect(RB::SessionOwnership).to receive(:owner?).with(an_instance_of(Rack::Request), session.id).and_return(false)
      expect(submit(session, token).status).to eq(403)
      expect(RB::Store.new.attempts.count).to eq(0)
    end

    it 'hands the ownership check the real request, so a script\'s X-Inferno-Session-Key reaches it' do
      token = registered
      session = event_session
      seen = nil
      allow(RB::SessionOwnership).to receive(:owner?) do |request, session_id|
        seen = [request.get_header('HTTP_X_INFERNO_SESSION_KEY'), request.get_header('HTTP_AUTHORIZATION'), session_id]
        true
      end
      response = Rack::MockRequest.new(app).post("#{base}/submissions",
                                                 'CONTENT_TYPE' => 'application/json',
                                                 'HTTP_AUTHORIZATION' => "Bearer #{token}",
                                                 'HTTP_X_INFERNO_SESSION_KEY' => 'owner-key-from-session-create',
                                                 input: JSON.generate(sessionId: session.id))
      expect(response.status).to eq(201)
      expect(seen).to eq(['owner-key-from-session-create', "Bearer #{token}", session.id])
      expect(every_board_row.to_s).not_to include('owner-key-from-session-create')
    end

    it 'accepts a bearer token with no Origin (CI), refuses a foreign Origin and a missing token' do
      token = registered
      session = event_session
      expect(submit(session, token, origin: nil).status).to eq(201)
      expect(submit(session, token, origin: 'https://elsewhere.example').status).to eq(403)
      expect(submit(session, nil, origin: nil).status).to eq(403)
      expect(submit(session, nil).status).to eq(401)
      expect(submit(session, 'Z' * 43).status).to eq(403)
    end

    it 'refuses submissions outside the event window and while archived, but allows practice' do
      token = registered
      session = event_session
      later = event_middleware(event, clock: -> { event.ends_at + 1 })
      expect(submit(session, token, target: later).status).to eq(409)
      upcoming = event_config(starts_at: (Time.now + 3600).iso8601)
      upcoming_token = register_team(event_middleware(upcoming), organisation: 'Team Early (synthetic)')['teamToken']
      expect(submit(session, upcoming_token, target: event_middleware(upcoming)).status).to eq(409)
      practice = practice_event
      practice_app = event_middleware(practice)
      practice_token = register_team(practice_app, organisation: 'Team Practice (synthetic)')['teamToken']
      response = submit(session, practice_token, target: practice_app)
      expect(response.status).to eq(201)
      expect(body(response)['attempt']['practice']).to be(true)
      archived = event_config(archived: true)
      expect(submit(session, token, target: event_middleware(archived)).status).to eq(409)
    end

    it 'refuses a session from a suite the event does not accept, or with no AU PS path run' do
      token = registered
      core = board_session(outcomes: { board_tests.first => 'pass' })
      expect(submit(core, token).status).to eq(422)
      capability_only = board_session(suite_id: 'au_ps_v100',
                                      outcomes: board_tests('au_ps_v100').select { |test| test.id.include?('_cs_') }
                                                                       .to_h { |test| [test, 'pass'] })
      response = submit(capability_only, token)
      expect(response.status).to eq(422)
      expect(body(response)['error']).to match(/nothing to score/)
    end

    it 'records a validator outage as unscored_retry that never replaces the best' do
      token = registered
      first = body(submit(event_session, token))['attempt']
      outage = event_session(
        outcomes: { 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid' => 'error' },
        messages: { 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid' =>
                      'Connection failed to validator at http://validator:3500.' }
      )
      second = body(submit(outage, token))
      expect(second['attempt']).to include('state' => 'unscored_retry', 'score' => 0)
      expect(second['attempt']['explanation']).to match(/not your fault/)
      expect(second['standing']['score']).to eq(first['score'])
      row = body(event_get(app, "#{base}/leaderboard"))['teams'].first
      expect(row).to include('score' => first['score'], 'attempts' => 2, 'latestUnscored' => true, 'latestState' => 'unscored_retry')
    end

    it 'records a run with AU PS Bundle Validation unticked as not_validated, which never replaces the best' do
      token = registered
      first = body(submit(event_session, token))['attempt']
      unticked = event_session(
        body: JSON.generate(test_document(sections: 9)),
        outcomes: { 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid' => 'omit' }
      )
      second = body(submit(unticked, token))
      expect(second['attempt']).to include('state' => 'not_validated', 'score' => 0)
      expect(second['attempt']['explanation']).to match(/AU PS Bundle Validation ticked/)
      expect(second['standing']['score']).to eq(first['score'])
    end

    it 'records a genuine failure as failed, worth 0' do
      token = registered
      failing = event_session(outcomes: { 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid' => 'fail' },
                              messages: { 'suite_generate_au_ps_using_ips_summary_validation_tests_bundle_validation_bundle_valid' =>
                                            'Bundle.entry[1]: a required element is missing' })
      expect(body(submit(failing, token))['attempt']).to include('state' => 'failed', 'score' => 0)
    end
  end

  describe 'the interop document copy' do
    it 'copies nothing unless both opt-ins are given' do
      token = registered
      session = event_session
      expect(submit(session, token).status).to eq(201)
      expect(submit(session, token, share: true).status).to eq(422)
      expect(event_post(app, "#{base}/submissions", { sessionId: session.id, shareDocument: 'yes' }, token: token).status)
        .to eq(422)
      expect(RB::Store.new.documents.count).to eq(0)
      expect(RB::Store.new.attempts.count).to eq(1)
      expect(every_board_row.to_s).not_to include(ResultsBoardEventSupport::DOC_MARKER)

      shared = body(submit(session, token, share: true, synthetic: true))
      expect(shared['document']).to include('requested' => true, 'shared' => true)
      stored = RB::Store.new.documents.first
      expect(stored[:content_json]).to eq(JSON.generate(test_document))
      expect(stored[:content_json]).to include(ResultsBoardEventSupport::DOC_MARKER)
    end

    it 'stores the parsed and re-serialised JSON, not the raw bytes' do
      token = registered
      raw = JSON.pretty_generate(test_document)
      submit(event_session(body: raw), token, share: true, synthetic: true)
      expect(RB::Store.new.documents.first[:content_json]).to eq(JSON.generate(JSON.parse(raw)))
    end

    it 'refuses a token-response-shaped body and anything else that is not a document Bundle' do
      token = registered
      token_response = JSON.generate(access_token: 'eyJ-token-body-marker', token_type: 'Bearer', expires_in: 300,
                                     refresh_token: 'refresh-marker')
      response = body(submit(event_session(body: token_response), token, share: true, synthetic: true))
      expect(response['document']).to include('shared' => false, 'note' => 'Only a FHIR Bundle can be shared.')
      searchset = JSON.generate(test_document.merge('type' => 'searchset'))
      expect(body(submit(event_session(body: searchset), token, share: true, synthetic: true))['document']['note'])
        .to eq('Only a Bundle of type document can be shared.')
      big = JSON.generate(test_document(extra: { 'padding' => 'x' * (RB::EventDocument::MAX_SHARE_BYTES + 10) }))
      expect(body(submit(event_session(body: big), token, share: true, synthetic: true))['document']['note'])
        .to match(/larger than 2 MB/)
      expect(RB::Store.new.documents.count).to eq(0)
      expect(every_board_row.to_s).not_to include('eyJ-token-body-marker')
      expect(every_board_row.to_s).not_to include('refresh-marker')
    end

    it 'takes the body only from the acquisition request, and the pasted Bundle only from bundle_resource' do
      token = registered
      other = JSON.generate(test_document(marker: 'Other request marker'))
      submit(event_session(extra_request_body: other), token, share: true, synthetic: true)
      expect(RB::Store.new.documents.first[:content_json]).to include(ResultsBoardEventSupport::DOC_MARKER)
      expect(every_board_row.to_s).not_to include('Other request marker')

      pasted = event_session(path: 'pasted', body: JSON.generate(test_document(marker: 'Pasted marker')))
      Inferno::Repositories::SessionData.new.save(test_session_id: pasted.id, name: 'other_bundle', type: 'textarea',
                                                  value: JSON.generate(test_document(marker: 'Wrong input marker')))
      result = body(submit(pasted, token, share: true, synthetic: true))
      expect(result['attempt']).to include('path' => 'pasted', 'state' => 'scored')
      expect(RB::Store.new.documents.where(status: 'shared').first[:content_json]).to include('Pasted marker')
      expect(every_board_row.to_s).not_to include('Wrong input marker')
    end

    it 'scores and shares the pasted Bundle the run validated, not a later bundle_resource value' do
      token = registered
      session = event_session(path: 'pasted', body: JSON.generate(test_document(sections: 1, marker: 'Validated marker')))
      before = body(submit(session, token))['attempt']
      # Core saves inputs to session_data before a run executes: a run started with a new
      # Bundle and cancelled while queued leaves session_data holding a Bundle nothing validated.
      Inferno::Repositories::SessionData.new.save(test_session_id: session.id, name: 'bundle_resource', type: 'textarea',
                                                  value: JSON.generate(test_document(sections: 9, marker: 'Unvalidated marker')))
      after = body(submit(session, token, share: true, synthetic: true))
      expect(after['attempt']['score']).to eq(before['score'])
      expect(after['attempt']['breakdown']['sections']['count']).to eq(1)
      expect(RB::Store.new.documents.first[:content_json]).to include('Validated marker')
      expect(every_board_row.to_s).not_to include('Unvalidated marker')
      expect(every_board_row.to_s).not_to include(BOARD_SECRET)
    end

    it 'does not count a validation pass from a different run than the document' do
      token = registered
      session = event_session
      validation = Inferno::Repositories::Results::Model.where(test_session_id: session.id)
                                                        .all.find { |row| row.test_id.end_with?('bundle_validation_bundle_valid') && row.test_id.include?('generate') }
      other_run = Inferno::Repositories::TestRuns.new.create(test_session_id: session.id, test_suite_id: 'au_ps_v100', status: 'done')
      validation.update(test_run_id: other_run.id)
      expect(body(submit(session, token))['attempt']).to include('state' => 'not_validated', 'score' => 0)
    end

    it 'drops Bundle.link, signature and meta.source and rewrites server fullUrls so the copy still resolves' do
      token = registered
      original = hosted_document(sections: 6).merge('signature' => { 'data' => 'c2lnbmF0dXJl' })
      result = body(submit(event_session(path: 'retrieved', body: JSON.generate(original)), token, share: true, synthetic: true))
      expect(result['document']).to include('shared' => true)
      stored = RB::Store.new.documents.first[:content_json]
      expect(stored).not_to include('ehr.example')
      expect(stored).not_to include(BOARD_SECRET)
      copy = JSON.parse(stored)
      expect(copy.keys).not_to include('link', 'signature')
      expect(all_keys(copy)).not_to include('source')
      expect(copy['meta']).to eq('lastUpdated' => '2026-12-01T00:00:00Z')
      expect(copy['entry'].map { |entry| entry['fullUrl'] }).to all(match(/\Aurn:uuid:\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/))
      full_urls = copy['entry'].map { |entry| entry['fullUrl'] }
      composition = copy['entry'][0]['resource']
      expect(full_urls).to include(composition['subject']['reference'])
      expect(composition['section'].flat_map { |section| section['entry'].map { |entry| entry['reference'] } })
        .to all(satisfy { |reference| full_urls.include?(reference) })
      expect(RB::EventScoring.populated_section_keys(copy)).to match_array(RB::EventScoring.populated_section_keys(original))
      expect(result['attempt']['breakdown']['sections']['count']).to eq(6)
    end

    it 'gives one fullUrl the same urn everywhere it appears' do
      document = hosted_document(sections: 2)
      document['entry'] << document['entry'][2].merge('resource' => { 'resourceType' => 'Basic', 'id' => 'b1' })
      copy = JSON.parse(RB::EventDocument.prepare_for_share(document, nil, origin: 'https://ehr.example',
                                                                          apply_redactor: false))
      expect(copy['entry'][2]['fullUrl']).to eq(copy['entry'][4]['fullUrl'])
      expect(copy['entry'][2]['fullUrl']).not_to eq(copy['entry'][3]['fullUrl'])
    end

    it 'refuses to share a document that still names the tested server or carries a credential, and still scores' do
      token = registered
      named = hosted_document
      named['entry'][1]['resource']['photo'] = [{ 'url' => 'https://EHR.example:8443/files/photo.png' }]
      credential = test_document
      credential['entry'][1]['resource']['text'] = { 'status' => 'generated',
                                                     'div' => '<div>Authorization: Bearer abcdefghijklmnopqrstuvwxyz0123</div>' }
      secret = test_document.merge('identifier' => { 'system' => 'urn:example', 'value' => 'client_secret=xyz' })
      [[named, 'retrieved', /still names the tested server/], [credential, 'generated', /shaped like a credential/],
       [secret, 'pasted', /shaped like a credential/]].each do |document, path, message|
        response = body(submit(event_session(path: path, body: JSON.generate(document)), token, share: true, synthetic: true))
        expect(response['attempt']).to include('state' => 'scored')
        expect(response['document']).to include('shared' => false, 'note' => a_string_matching(message))
      end
      expect(RB::Store.new.documents.count).to eq(0)
      expect(every_board_row.to_s).not_to include('ehr.example')
      expect(RB::Store.new.attempts.count).to eq(3)
    end

    it 'passes the document through the #248 redactor when the image carries it' do
      token = registered
      session = event_session
      calls = []
      redactor = Module.new do
        define_singleton_method(:for_session) do |session_id|
          calls << session_id
          Class.new { def redact(bundle) = bundle.merge('id' => 'redacted-by-248') }.new
        end
      end
      stub_const('InfernoPlatformTemplate::SessionRedaction', redactor)
      submit(session, token, share: true, synthetic: true)
      expect(calls).to eq([session.id])
      expect(JSON.parse(RB::Store.new.documents.first[:content_json])['id']).to eq('redacted-by-248')
    end
  end

  describe 'redaction across event routes' do
    it 'never stores or serves session data or the session ID' do
      token = registered
      other = registered('Team Other (synthetic)')
      session = event_session(path: 'retrieved', body: JSON.generate(hosted_document))
      expect(Inferno::Repositories::Requests::Model.where(test_session_id: session.id).all.map(&:values).to_s)
        .to include(BOARD_SECRET)

      submitted = submit(session, token, share: true, synthetic: true)
      expect(submitted.status).to eq(201)
      document_id = body(submitted)['document']['id']
      report = event_post(app, "#{base}/reports", { documentId: document_id, outcome: 'loaded', note: 'Loaded fine',
                                                    screenshot: Base64.strict_encode64(png_bytes),
                                                    consent: { publicReport: true } }, token: other)
      expect(report.status).to eq(201)
      report_id = body(report)['report']['id']

      responses = [submitted, report] + [
        base, "#{base}/leaderboard", "#{base}/exchange", "#{base}/reports", "#{base}/reports?document=#{document_id}",
        "#{base}/reports/#{report_id}", "/board/fhir/DocumentReference/#{report_id}", '/board/api/events'
      ].map { |path| event_get(app, path) } + [
        event_get(app, "#{base}/team", token: token), event_get(app, "/board/fhir/Bundle/#{document_id}", token: other)
      ]
      expect(responses.map(&:status).uniq).to eq([201, 200]).or eq([200, 201])
      expect(body(submitted)['document']).to include('shared' => true)
      expect(RB::Store.new.documents.first[:content_json]).to include('urn:uuid:')
      stored = every_board_row.map { |row| row.except(:screenshot) }
      everything = (responses.map(&:body) + responses.map { |response| response.headers.to_a.to_s } + [stored.to_s]).join("\n")
      expect(everything).not_to include(BOARD_SECRET)
      expect(everything).not_to include('ehr.example')
      expect(everything).not_to include(session.id)
      reference = RB::Store.new.attempts.first[:session_reference]
      expect(reference).to eq(InfernoPlatformTemplate::FeedbackReference.for(session.id))
      responses.each { |response| expect(response.body).not_to include(reference) }
      expect(RB::Store.new.attempts.first.keys).not_to include(:session_id, :test_session_id)
    end
  end

  describe 'the exchange' do
    let(:owner) { registered('Team Owner (synthetic)') }
    let(:reader) { registered('Team Reader (synthetic)') }
    let(:document_id) { body(submit(event_session, owner, share: true, synthetic: true))['document']['id'] }

    it 'serves a shared document only to a team of the same event presenting its token, and not once archived' do
      expect(event_get(app, "/board/fhir/Bundle/#{document_id}").status).to eq(401)
      expect(event_get(app, "/board/fhir/Bundle/#{document_id}", token: 'Q' * 43).status).to eq(403)
      other_event = event_config(id: 'other-event')
      both = event_middleware([event, other_event])
      outsider = register_team(both, 'other-event')['teamToken']
      expect(event_get(both, "/board/fhir/Bundle/#{document_id}", token: outsider).status).to eq(403)
      response = event_get(app, "/board/fhir/Bundle/#{document_id}", token: reader)
      expect(response.status).to eq(200)
      expect(response.headers['Content-Type']).to eq('application/fhir+json')
      expect(JSON.parse(response.body)).to include('resourceType' => 'Bundle', 'type' => 'document')
      archived = event_middleware(event_config(archived: true))
      expect(event_get(archived, "/board/fhir/Bundle/#{document_id}", token: reader).status).to eq(403)
    end

    it 'lists shared documents publicly with sections and size, hiding unlisted team names' do
      hidden = registered('Team Hidden (synthetic)', listed: false)
      submit(event_session, hidden, share: true, synthetic: true)
      document_id
      exchange = body(event_get(app, "#{base}/exchange"))
      expect(exchange['exchangeNote']).to eq(RB::EXCHANGE_UNSCORED)
      expect(exchange['documents'].map { |doc| doc['team']['name'] }).to contain_exactly('Team Owner (synthetic)', nil)
      expect(exchange['documents'].first['sections']).to include('count' => 3)
      expect(exchange['documents'].first['sizeBytes']).to be > 100
      expect(exchange.to_s).not_to include('Team Hidden')
      expect(body(event_get(app, "#{base}/leaderboard")).to_s).not_to include('Team Hidden')
    end

    it 'validates screenshots by magic bytes and size and serves them with locked-down headers' do
      post = lambda do |screenshot, token: reader, **extra|
        event_post(app, "#{base}/reports", { documentId: document_id, outcome: 'loaded_with_issues', note: "Line one\u0000",
                                             screenshot: screenshot, consent: { publicReport: true } }.merge(extra), token: token)
      end
      svg = Base64.strict_encode64('<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>')
      expect(post.call(svg).status).to eq(422)
      html_as_png = Base64.strict_encode64("\x89PNG\r\n\x1A\n<html>".b)
      expect(post.call(html_as_png).status).to eq(422)
      expect(post.call('not base64!').status).to eq(422)
      too_big = Base64.strict_encode64(png_bytes + ('0' * RB::Screenshot::MAX_BYTES))
      expect(post.call(too_big).status).to eq(413).or eq(422)
      expect(post.call(nil, consent: {}).status).to eq(422)
      expect(post.call(nil, outcome: 'great').status).to eq(422)
      expect(post.call(nil, note: 'See https://vendor.example').status).to eq(422)
      expect(post.call(nil, note: "See \uFF48\uFF54\uFF54\uFF50\uFF53\uFF1A\uFF0F\uFF0Fvendor.example").status).to eq(422)
      expect(post.call(nil, token: owner).status).to eq(422)

      created = post.call("data:image/png;base64,#{Base64.strict_encode64(png_bytes)}")
      expect(created.status).to eq(201)
      report = body(created)['report']
      expect(report['note']).to eq('Line one')
      expect(report['screenshot']).to include('contentType' => 'image/png', 'bytes' => png_bytes.bytesize)

      shot = event_get(app, "#{base}/reports/#{report['id']}/screenshot")
      expect(shot.status).to eq(200)
      expect(shot.body.b).to eq(png_bytes)
      expect(shot.headers).to include('Content-Type' => 'image/png', 'X-Content-Type-Options' => 'nosniff',
                                      'Content-Disposition' => 'inline; filename="report-screenshot.png"',
                                      'Content-Security-Policy' => "default-src 'none'")
      jpeg = "\xFF\xD8\xFF\xE0".b + ("\x00".b * 200) + "\xFF\xD9".b
      jpeg_report = body(post.call(Base64.strict_encode64(jpeg)))['report']
      expect(event_get(app, "#{base}/reports/#{jpeg_report['id']}/screenshot").headers['Content-Type']).to eq('image/jpeg')
    end

    it 'lists reports publicly, serves one as a DocumentReference and lets only its team delete it' do
      report = body(event_post(app, "#{base}/reports", { documentId: document_id, outcome: 'loaded', note: 'Rendered',
                                                         screenshot: Base64.strict_encode64(png_bytes),
                                                         consent: { publicReport: true } }, token: reader))['report']
      listed = body(event_get(app, "#{base}/reports?document=#{document_id}"))
      expect(listed['reports'].map { |row| row['id'] }).to eq([report['id']])
      expect(listed['publicNote']).to match(/public/)

      reference = body(event_get(app, "/board/fhir/DocumentReference/#{report['id']}"))
      expect(reference).to include('resourceType' => 'DocumentReference', 'status' => 'current')
      expect(reference['custodian']['display']).to start_with('Team Owner (synthetic)')
      expect(reference['author'][0]['display']).to start_with('Team Reader (synthetic)')
      attachment = reference['content'][0]['attachment']
      expect(attachment).to include('contentType' => 'image/png',
                                    'url' => "http://example.org#{base}/reports/#{report['id']}/screenshot")
      expect(attachment).not_to have_key('data')
      expect(reference['context']['related'][0]['reference']).to eq("http://example.org/board/fhir/Bundle/#{document_id}")

      delete = lambda do |token, origin: ResultsBoardSupport::ORIGIN|
        Rack::MockRequest.new(app).request('DELETE', "#{base}/reports/#{report['id']}",
                                           'HTTP_ORIGIN' => origin, 'HTTP_AUTHORIZATION' => "Bearer #{token}")
      end
      expect(delete.call(owner).status).to eq(404)
      expect(delete.call(reader, origin: 'https://elsewhere.example').status).to eq(403)
      expect(delete.call(reader).status).to eq(200)
      expect(RB::Store.new.reports.count).to eq(0)
    end

    it 'lets the owning team unshare its document: content deleted, id 410, reports kept and marked' do
      report = body(event_post(app, "#{base}/reports", { documentId: document_id, outcome: 'loaded',
                                                         consent: { publicReport: true } }, token: reader))['report']
      expect(body(event_get(app, "#{base}/team", token: owner))['document']).to include('id' => document_id)
      unshare = lambda do |token, origin: ResultsBoardSupport::ORIGIN|
        env = { 'HTTP_ORIGIN' => origin }
        env['HTTP_AUTHORIZATION'] = "Bearer #{token}" if token
        Rack::MockRequest.new(app).request('DELETE', "#{base}/documents/#{document_id}", env)
      end
      expect(unshare.call(nil).status).to eq(401)
      expect(unshare.call(owner, origin: 'https://elsewhere.example').status).to eq(403)
      expect(unshare.call(reader).status).to eq(404)
      response = unshare.call(owner)
      expect([response.status, body(response)]).to eq([200, { 'id' => document_id, 'status' => 'withdrawn' }])

      stored = RB::Store.new.documents.where(public_id: document_id).first
      expect(stored).to include(status: 'withdrawn', content_json: '', size_bytes: 0)
      expect(every_board_row.to_s).not_to include(ResultsBoardEventSupport::DOC_MARKER)
      gone = event_get(app, "/board/fhir/Bundle/#{document_id}", token: reader)
      expect([gone.status, body(gone)['resourceType']]).to eq([410, 'OperationOutcome'])
      expect(body(event_get(app, "#{base}/exchange"))['documents']).to be_empty
      expect(body(event_get(app, "#{base}/reports/#{report['id']}"))).to include('documentStatus' => 'withdrawn')
      expect(body(event_get(app, "#{base}/team", token: owner))['document']).to be_nil
    end

    it 'deletes a superseded document\'s content at supersede time, and its id answers 410' do
      first = document_id
      second = body(submit(event_session(body: JSON.generate(test_document(marker: 'Second marker'))), owner,
                           share: true, synthetic: true))['document']['id']
      expect(event_get(app, "/board/fhir/Bundle/#{first}", token: reader).status).to eq(410)
      expect(event_get(app, "/board/fhir/Bundle/#{second}", token: reader).status).to eq(200)
      expect(RB::Store.new.documents.where(public_id: first).get(:content_json)).to eq('')
      expect(every_board_row.to_s).not_to include(ResultsBoardEventSupport::DOC_MARKER)
    end

    it 'keeps one report per reporting team per document, the newest replacing the older and its screenshot' do
      post = lambda do |outcome, screenshot|
        event_post(app, "#{base}/reports", { documentId: document_id, outcome: outcome, screenshot: screenshot,
                                             consent: { publicReport: true } }, token: reader)
      end
      first = body(post.call('failed_to_load', Base64.strict_encode64(png_bytes)))['report']
      second = post.call('loaded', nil)
      expect(second.status).to eq(201)
      expect(RB::Store.new.reports.select_map(%i[outcome screenshot_bytes])).to eq([['loaded', nil]])
      expect(event_get(app, "#{base}/reports/#{first['id']}/screenshot").status).to eq(404)
      store = RB::Store.new
      duplicate = store.reports.first.except(:id).merge(public_id: 'D' * 22)
      expect { store.reports.insert(duplicate) }.to raise_error(Sequel::UniqueConstraintViolation)
    end

    it 'refuses a screenshot once the event\'s screenshot storage is used up, and says so' do
      small = event_config(screenshot_storage_mb: 1)
      small_app = event_middleware(small)
      owner_token = register_team(small_app, organisation: 'Team Owner (synthetic)')['teamToken']
      doc = body(submit(event_session, owner_token, share: true, synthetic: true, target: small_app))['document']['id']
      big = Base64.strict_encode64(png_bytes + ('0' * 700_000))
      post = lambda do |token, screenshot|
        event_post(small_app, "#{base}/reports", { documentId: doc, outcome: 'loaded', screenshot: screenshot,
                                                   consent: { publicReport: true } }, token: token)
      end
      first = register_team(small_app, organisation: 'Team First (synthetic)')['teamToken']
      second = register_team(small_app, organisation: 'Team Second (synthetic)')['teamToken']
      expect(post.call(first, big).status).to eq(201)
      full = post.call(second, big)
      expect(full.status).to eq(507)
      expect(body(full)['error']).to match(/screenshot storage is full/)
      expect(post.call(second, nil).status).to eq(201)
      # Replacing your own report frees its screenshot first.
      expect(post.call(first, big).status).to eq(201)
      expect(RB::Store.new.reports.sum(:screenshot_bytes)).to be <= 1024 * 1024
    end

    it 'checks length, kill switch, token and limiter before reading or decoding a report body' do
      document_id
      unread = Object.new.tap { |input| def input.read(*) = raise('the body was read') }
      env = lambda do |token: nil, length: '100'|
        request = Rack::MockRequest.env_for("#{base}/reports", method: 'POST', 'CONTENT_TYPE' => 'application/json',
                                                                'HTTP_ORIGIN' => ResultsBoardSupport::ORIGIN)
        request['HTTP_AUTHORIZATION'] = "Bearer #{token}" if token
        request['rack.input'] = unread
        length ? request.merge('CONTENT_LENGTH' => length) : request.except('CONTENT_LENGTH')
      end
      call = ->(**options) { app.call(env.call(**options))[0] }
      expect(call.call(length: (RB::EventApi::MAX_REPORT_BYTES + 1).to_s)).to eq(413)
      expect(call.call(length: nil)).to eq(411)
      expect(call.call).to eq(401)
      expect(call.call(token: 'Q' * 43)).to eq(403)

      limiter = board_limiter(admit_event: :ok)
      paused_app = event_middleware(event, limiter: limiter)
      allow(limiter).to receive(:disabled?).and_return(true)
      expect(paused_app.call(env.call(token: reader))[0]).to eq(503)
      expect(limiter).not_to have_received(:admit_event)

      # A bad screenshot with no token is refused for the token, before it is decoded.
      bad = event_post(app, "#{base}/reports", { documentId: document_id, outcome: 'loaded', screenshot: 'not base64!',
                                                 consent: { publicReport: true } })
      expect(bad.status).to eq(401)
    end

    it 'rejects every write once the event is archived' do
      document_id
      archived = event_middleware(event_config(archived: true))
      expect(register_team(archived)['status']).to eq(409)
      expect(submit(event_session, owner, target: archived).status).to eq(409)
      expect(event_post(archived, "#{base}/reports", { documentId: document_id, outcome: 'loaded',
                                                       consent: { publicReport: true } }, token: reader).status).to eq(409)
      expect(event_post(archived, "#{base}/team", { listed: false }, token: owner).status).to eq(409)
    end
  end

  describe 'list reads' do
    def capture_sql
      statements = []
      db = Inferno::Application['db.connection']
      logger = Class.new do
        %i[debug info].each { |level| define_method(level) { |message| statements << message } }
        %i[warn error].each { |level| define_method(level) { |*| nil } }
      end.new
      db.loggers << logger
      yield
      statements
    ensure
      db.loggers.delete(logger)
    end

    it 'never reads summary or document content for a list, and selects named columns only' do
      owner = registered('Team Owner (synthetic)')
      reader = registered('Team Reader (synthetic)')
      document_id = body(submit(event_session, owner, share: true, synthetic: true))['document']['id']
      submit(event_session, reader)
      event_post(app, "#{base}/reports", { documentId: document_id, outcome: 'loaded', consent: { publicReport: true } },
                 token: reader)
      board_app = RB::Middleware.new(->(_env) { [404, {}, []] }, enabled: true, limiter: board_limiter)
      board_post(board_app, '/board/api/entries', sessionId: board_session.id, publisher: declaration, consent: consent)

      statements = capture_sql do
        ["#{base}/leaderboard", "#{base}/exchange", "#{base}/reports", "#{base}/reports?document=#{document_id}",
         '/board/api/boards', '/board/api/boards/au_core_v200'].each { |path| expect(event_get(app, path).status).to eq(200) }
        expect(event_get(app, "#{base}/team", token: owner).status).to eq(200)
      end
      board_reads = statements.grep(/board_(attempts|entries|documents|reports)/)
      expect(board_reads).not_to be_empty
      expect(board_reads.grep(/summary_json|content_json|"screenshot"(?!_)|SELECT \*/)).to eq([])
    end

    it 'caps every list route at Store::LIST_LIMIT rows in a stable order' do
      stub_const('InfernoPlatformTemplate::ResultsBoard::Store::LIST_LIMIT', 2)
      tokens = %w[Alpha Bravo Charlie].map { |name| registered("Team #{name} (synthetic)") }
      documents = tokens.map { |token| body(submit(event_session, token, share: true, synthetic: true))['document']['id'] }
      [tokens[1], tokens[2]].each do |token|
        event_post(app, "#{base}/reports", { documentId: documents[0], outcome: 'loaded', consent: { publicReport: true } },
                   token: token)
      end
      event_post(app, "#{base}/reports", { documentId: documents[1], outcome: 'loaded', consent: { publicReport: true } },
                 token: tokens[0])
      expect(body(event_get(app, "#{base}/leaderboard"))['teams'].size).to eq(2)
      expect(body(event_get(app, "#{base}/exchange"))['documents'].map { |doc| doc['id'] }).to eq(documents.first(2))
      expect(body(event_get(app, "#{base}/reports"))['reports'].size).to eq(2)

      board_app = RB::Middleware.new(->(_env) { [404, {}, []] }, enabled: true, limiter: board_limiter)
      %w[One Two Three].each do |name|
        board_post(board_app, '/board/api/entries', sessionId: board_session.id,
                                                    publisher: declaration(organisation: "Synthetic Vendor #{name}"), consent: consent)
      end
      entries = body(board_get(board_app, '/board/api/boards/au_core_v200'))['entries']
      expect(entries.map { |entry| entry['publisher']['organisation'] }).to eq(['Synthetic Vendor Three', 'Synthetic Vendor Two'])
      expect(entries.first['totals']['required']).to include('pass' => 3)
    end
  end

  describe 'event reads' do
    it 'describes the event, its state and its rules from its own points, with the game notice' do
      custom = event_config(scoring: { 'generated' => 75, 'per_section' => 5 })
      data = body(event_get(event_middleware(custom), base))
      expect(data).to include('state' => 'live', 'practice' => false, 'game' => RB::EVENT_GAME, 'notice' => RB::NOTICE)
      expect(data['rules'].first).to include('earns 75 points')
      expect(data['rules']).to include(a_string_including('adds 5 points'))
      expect(data.to_s).not_to include('code_env')
    end

    it 'ranks listed teams only, with breakdown, path, attempts and the time the score was reached' do
      first = registered('Team First (synthetic)')
      hidden = registered('Team Hidden (synthetic)', listed: false)
      submit(event_session(path: 'pasted'), first)
      submit(event_session, hidden)
      board = body(event_get(app, "#{base}/leaderboard"))
      expect(board['teams'].size).to eq(1)
      expect(board['teams'][0]).to include('rank' => 1, 'path' => 'pasted', 'attempts' => 1)
      expect(board['teams'][0]['breakdown']).to include('base' => 10)
      expect(board['teams'][0]['reachedAt']).to match(/\A\d{4}-/)
      expect(board['unlistedTeams']).to eq(1)
      expect(board['game']).to eq(RB::EVENT_GAME)
    end
  end
end
