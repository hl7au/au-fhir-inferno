# Every route's access decision for hl7au/au-fhir-inferno#248
# (docs/session-access-control.md). Requests go through the real Inferno router and
# controllers with SessionAccessPatch applied, so a change to inferno_core's routing or a
# controller's behaviour shows up here rather than in production.
require 'inferno/apps/web/application'
require_relative '../../lib/inferno_platform_template/session_access_patch'

RSpec.describe InfernoPlatformTemplate::SessionAccessPatch do
  let(:suite_id) { 'au_core_v300_preview1' }
  let(:base) { Inferno::Application['base_path'].present? ? "/#{Inferno::Application['base_path']}" : '' }
  let(:app) { Rack::MockRequest.new(Inferno::Web.app) }
  let(:access) { InfernoPlatformTemplate::SessionAccess }
  let(:marker) { InfernoPlatformTemplate::SessionRedaction::MARKER }

  # Secrets planted in every place a session can hold one. None of these strings may
  # reach a viewer.
  let(:secrets) do
    {
      access_token: 'AT-planted-access-token-0001',
      refresh_token: 'RT-planted-refresh-token-0002',
      client_secret: 'CS-planted-client-secret-0003',
      header_value: 'planted-api-key-0004',
      cookie: 'sid=planted-cookie-0005',
      set_cookie: 'sid=planted-set-cookie-0006'
    }
  end

  let(:smart_credentials) do
    {
      access_token: secrets[:access_token],
      refresh_token: secrets[:refresh_token],
      client_secret: secrets[:client_secret],
      client_id: 'visible-client-id',
      token_url: 'https://auth.example.org/token'
    }.to_json
  end

  before(:all) { described_class.apply! }

  before do
    allow(Inferno::Jobs).to receive(:perform)
  end

  def cookie_for(session_id, key)
    { 'HTTP_COOKIE' => "#{access::COOKIE_NAME}=#{Rack::Utils.escape("#{session_id}:#{key}")}" }
  end

  def owner_env = cookie_for(session.id, owner_key)

  def seed_session(owned: true)
    test_session = repo_create(:test_session, test_suite_id: suite_id)
    key = owned ? access.mint!(test_session.id) : nil
    data_repo = Inferno::Repositories::SessionData.new
    data_repo.save(test_session_id: test_session.id, name: 'url', value: 'https://fhir.example.org', type: 'text')
    data_repo.save(test_session_id: test_session.id, name: 'smart_credentials', value: smart_credentials,
                   type: 'oauth_credentials')
    data_repo.save(test_session_id: test_session.id, name: 'header_name', value: 'X-Vendor-Key', type: 'text')
    data_repo.save(test_session_id: test_session.id, name: 'header_value', value: secrets[:header_value],
                   type: 'text')

    # The test_run factory drops test_session_id, so the run is created directly.
    test_run = Inferno::Repositories::TestRuns.new.create(
      test_session_id: test_session.id, test_suite_id: suite_id, status: 'done'
    )
    result = repo_create(
      :result,
      test_run:,
      test_session:,
      test_run_id: test_run.id,
      test_session_id: test_session.id,
      runnable: { test_suite_id: suite_id },
      input_json: [
        { name: 'url', value: 'https://fhir.example.org', type: 'text' },
        { name: 'smart_credentials', value: smart_credentials, type: 'oauth_credentials' },
        { name: 'header_value', value: secrets[:header_value], type: 'text' }
      ].to_json,
      output_json: [{ name: 'smart_credentials', value: smart_credentials, type: 'oauth_credentials' }].to_json
    )
    request = repo_create(
      :request,
      result:,
      test_session_id: test_session.id,
      url: "https://fhir.example.org/Patient?access_token=#{secrets[:access_token]}",
      headers: [
        { type: 'request', name: 'Authorization', value: "Bearer #{secrets[:access_token]}" },
        { type: 'request', name: 'X-Vendor-Key', value: secrets[:header_value] },
        { type: 'request', name: 'Cookie', value: secrets[:cookie] },
        { type: 'request', name: 'Accept', value: 'application/fhir+json' },
        { type: 'response', name: 'Set-Cookie', value: secrets[:set_cookie] }
      ],
      request_body: "grant_type=refresh_token&refresh_token=#{secrets[:refresh_token]}" \
                    "&client_secret=#{secrets[:client_secret]}",
      response_body: { access_token: secrets[:access_token], token_type: 'Bearer', expires_in: 3600 }.to_json
    )
    [test_session, key, test_run, result, request]
  end

  let(:seeded) { seed_session }
  let(:session) { seeded[0] }
  let(:owner_key) { seeded[1] }
  let(:test_run) { seeded[2] }
  let(:result) { seeded[3] }
  let(:request_record) { seeded[4] }

  def expect_no_secrets(body)
    secrets.each_value { |secret| expect(body).not_to include(secret) }
    expect(body).not_to include(secrets[:access_token].delete_prefix('AT-'))
  end

  def read_routes(session_id, run_id, result_id, request_id)
    {
      'session_data' => "#{base}/api/test_sessions/#{session_id}/session_data",
      'results' => "#{base}/api/test_sessions/#{session_id}/results",
      'results all' => "#{base}/api/test_sessions/#{session_id}/results?all=true",
      'last_test_run' => "#{base}/api/test_sessions/#{session_id}/last_test_run",
      'test_run' => "#{base}/api/test_runs/#{run_id}?include_results=true",
      'test_run results' => "#{base}/api/test_runs/#{run_id}/results",
      'io input' => "#{base}/api/test_sessions/#{session_id}/results/#{result_id}/io/inputs/smart_credentials",
      'io header input' => "#{base}/api/test_sessions/#{session_id}/results/#{result_id}/io/inputs/header_value",
      'io output' => "#{base}/api/test_sessions/#{session_id}/results/#{result_id}/io/outputs/smart_credentials",
      'request' => "#{base}/api/requests/#{request_id}"
    }
  end

  describe 'policy coverage' do
    it 'classifies every controller inferno_core defines' do
      expect(described_class.unclassified_controllers).to eq([])
    end

    it 'names only controllers that exist' do
      described_class::POLICIES.each_key { |name| expect { Object.const_get(name) }.not_to raise_error }
    end

    it 'routes every policy-bearing controller (no dead entries)' do
      routed = described_class.controller_classes.map(&:name)
      expect(described_class::POLICIES.keys).to match_array(routed)
    end

    # The constant walk above only sees classes under Inferno::Web::Controllers. This
    # reads the router itself: every controller it routes to has a policy, and every
    # other route is one of the known lambdas that serve no session data.
    it "matches inferno_core's router" do
      source = File.read(File.join(Gem.loaded_specs['inferno_core'].full_gem_path, 'lib/inferno/apps/web/router.rb'))
      routed = source.scan(/to: (Inferno::Web::Controllers::[\w:]+)/).flatten.uniq
      expect(routed - described_class::POLICIES.keys).to eq([])

      # Inline (lambda) routes: version, root, JWKS, suite and test-kit landing pages.
      # All are GETs of static or public data; none takes a session ID.
      lambda_routes = source.scan(/^\s*(get|post|put|delete) ([^,]+),\s*to: (?:lambda|->|CLIENT_PAGE_RESPONSE)/m)
                            .map { |verb, path| "#{verb} #{path}" }
      expect(lambda_routes).to contain_exactly("get '/version'", "get '/'", "get '/jwks.json'", 'get suite_path',
                                               'get "/#{test_kit.url_fragment}"', "get '/'")
      # Every write verb goes to a classified controller.
      writes = source.scan(/^\s*(?:post|put|delete) [^\n]*\n?[^\n]*to: ([\w:]+)/).flatten
      expect(writes.size).to eq(6)
      expect(writes).to all(start_with('Inferno::Web::Controllers::'))
    end
  end

  describe 'session creation' do
    it 'mints an owner key on POST /api/test_sessions, stores only its digest and sets the cookie' do
      response = app.post("#{base}/api/test_sessions?test_suite_id=#{suite_id}")

      expect(response.status).to eq(200)
      body = JSON.parse(response.body)
      key = body.fetch('owner_key')
      expect(key.length).to be >= 43
      expect(body['test_suite_id']).to eq(suite_id)

      stored = access.db[access::TABLE].where(test_session_id: body['id']).first
      expect(stored[:key_digest]).to eq(Digest::SHA256.hexdigest(key))
      expect(stored.values).not_to include(key)

      cookie = response.headers['Set-Cookie']
      expect(cookie).to include("#{access::COOKIE_NAME}=")
      expect(cookie).to match(/httponly/i)
      expect(cookie).to match(/samesite=lax/i)
      expect(cookie).to include('path=/')
      expect(access.level(cookie_for(body['id'], key), body['id'])).to eq(:owner)
    end

    it 'keeps the key out of the response body for a browser (cookie only)' do
      response = app.post("#{base}/api/test_sessions?test_suite_id=#{suite_id}",
                          'HTTP_SEC_FETCH_MODE' => 'cors', 'HTTP_SEC_FETCH_SITE' => 'same-origin')
      expect(response.status).to eq(200)
      expect(JSON.parse(response.body)).not_to have_key('owner_key')
      expect(response.headers['Set-Cookie']).to include("#{access::COOKIE_NAME}=")
    end

    it 'returns the key to a Node fetch client, which sends Sec-Fetch-Mode but not Sec-Fetch-Site' do
      response = app.post("#{base}/api/test_sessions?test_suite_id=#{suite_id}", 'HTTP_SEC_FETCH_MODE' => 'cors')
      expect(JSON.parse(response.body)).to have_key('owner_key')
    end

    it 'trusts the __Host- cookie even when a proxy chain makes the request look like http' do
      response = app.post("#{base}/api/test_sessions?test_suite_id=#{suite_id}", 'HTTPS' => 'on')
      body = JSON.parse(response.body)
      env = { 'HTTP_X_FORWARDED_PROTO' => 'http,https', 'HTTP_COOKIE' => response.headers['Set-Cookie'][/\A[^;]+/] }
      expect(access.level(env, body['id'])).to eq(:owner)
    end

    it 'uses a __Host- prefixed, Secure cookie over https' do
      response = app.post("#{base}/api/test_sessions?test_suite_id=#{suite_id}", 'HTTPS' => 'on')
      cookie = response.headers['Set-Cookie']
      expect(cookie).to start_with("#{access::SECURE_COOKIE_NAME}=")
      expect(cookie).to match(/; secure/i)

      body = JSON.parse(response.body)
      env = { 'HTTPS' => 'on', 'HTTP_COOKIE' => cookie[/\A[^;]+/] }
      expect(access.level(env, body['id'])).to eq(:owner)
      # A plain-named cookie, as a sibling subdomain could set, is ignored over https.
      plain = { 'HTTPS' => 'on',
                'HTTP_COOKIE' => "#{access::COOKIE_NAME}=#{Rack::Utils.escape("#{body['id']}:#{body['owner_key']}")}" }
      expect(access.level(plain, body['id'])).to eq(:viewer)
    end

    it 'mints an owner key on the session form POST and sets the cookie on the redirect' do
      response = app.post("#{base}/#{suite_id}")

      expect(response.status).to eq(302)
      session_id = response.headers['Location'].split('/').last
      expect(access.stored_digest(session_id)).to be_present
      expect(response.headers['Set-Cookie']).to include("#{access::COOKIE_NAME}=")
    end

    it 'keeps earlier sessions in the cookie when a browser creates another' do
      first = app.post("#{base}/api/test_sessions?test_suite_id=#{suite_id}")
      first_body = JSON.parse(first.body)
      jar = first.headers['Set-Cookie'][/\A[^;]+/]

      second = app.post("#{base}/api/test_sessions?test_suite_id=#{suite_id}", 'HTTP_COOKIE' => jar)
      env = { 'HTTP_COOKIE' => second.headers['Set-Cookie'][/\A[^;]+/] }

      expect(access.level(env, first_body['id'])).to eq(:owner)
      expect(access.level(env, JSON.parse(second.body)['id'])).to eq(:owner)
    end

    it 'caps the cookie at MAX_COOKIE_ENTRIES, dropping the oldest' do
      entries = (1..access::MAX_COOKIE_ENTRIES).map { |i| "old#{i}:key#{i}" }.join('|')
      env = { 'HTTP_COOKIE' => "#{access::COOKIE_NAME}=#{Rack::Utils.escape(entries)}" }
      response = Rack::Response.new
      access.remember_in_cookie(env, response, 'newest', 'newkey')

      value = Rack::Utils.unescape(response.headers['Set-Cookie'][/=([^;]+)/, 1])
      ids = value.split('|').map { |entry| entry.split(':').first }
      expect(ids.length).to eq(access::MAX_COOKIE_ENTRIES)
      expect(ids.first).to eq('newest')
      expect(ids).not_to include("old#{access::MAX_COOKIE_ENTRIES}")
    end
  end

  describe 'access levels' do
    it 'is :owner with the cookie, :owner with the header, :viewer with neither' do
      expect(access.level(owner_env, session.id)).to eq(:owner)
      expect(access.level({ 'HTTP_X_INFERNO_SESSION_KEY' => owner_key }, session.id)).to eq(:owner)
      expect(access.level({}, session.id)).to eq(:viewer)
    end

    it "is :viewer with a wrong key or another session's key" do
      other_session, other_key, = seed_session
      expect(access.level(cookie_for(session.id, 'not-the-key'), session.id)).to eq(:viewer)
      expect(access.level(cookie_for(other_session.id, other_key), session.id)).to eq(:viewer)
      expect(access.level({ 'HTTP_X_INFERNO_SESSION_KEY' => other_key }, session.id)).to eq(:viewer)
    end

    it 'is :legacy for a session with no owner record' do
      legacy_session, = seed_session(owned: false)
      expect(access.level({}, legacy_session.id)).to eq(:legacy)
    end
  end

  describe 'read routes' do
    let(:routes) { read_routes(session.id, test_run.id, result.id, request_record.id) }

    it 'returns the owner every secret unchanged (cookie)' do
      routes.each do |label, path|
        response = app.get(path, owner_env)
        expect(response.status).to eq(200), "#{label}: #{response.status}"
        expect(response.body).not_to include(marker), label
      end
      expect(app.get(routes['session_data'], owner_env).body).to include(secrets[:client_secret])
      expect(app.get(routes['request'], owner_env).body).to include(secrets[:access_token])
    end

    it 'returns the owner every secret unchanged (header)' do
      response = app.get(routes['session_data'], 'HTTP_X_INFERNO_SESSION_KEY' => owner_key)
      expect(response.body).to include(secrets[:client_secret], secrets[:header_value])
    end

    it 'marks every read response no-store, for owner and viewer alike' do
      routes.each do |label, path|
        [{}, owner_env].each do |env|
          response = app.get(path, env)
          expect(response.headers['Cache-Control']).to eq('no-store'), label
          expect(response.headers['Vary']).to include('Cookie'), label
        end
      end
    end

    it 'gives a viewer every read route with no secret in it' do
      routes.each do |label, path|
        response = app.get(path)
        expect(response.status).to eq(200), "#{label}: #{response.status}"
        expect_no_secrets(response.body)
        # last_test_run carries neither inputs nor results here, so nothing to redact.
        expect(response.body).to include(marker), label unless label == 'last_test_run'
      end
    end

    it 'keeps what a viewer legitimately needs' do
      session_data = JSON.parse(app.get(routes['session_data']).body).to_h { |d| [d['name'], d['value']] }
      expect(session_data['url']).to eq('https://fhir.example.org')
      expect(session_data['header_name']).to eq('X-Vendor-Key')
      expect(session_data['header_value']).to eq(marker)
      creds = JSON.parse(session_data['smart_credentials'])
      expect(creds).to include('client_id' => 'visible-client-id', 'token_url' => 'https://auth.example.org/token',
                               'access_token' => marker, 'client_secret' => marker, 'refresh_token' => marker)

      results = JSON.parse(app.get(routes['results']).body)
      expect(results.first).to include('id' => result.id, 'result' => 'pass', 'test_suite_id' => suite_id)

      request = JSON.parse(app.get(routes['request']).body)
      expect(request['url']).to eq("https://fhir.example.org/Patient?access_token=#{marker}")
      headers = request['request_headers'].to_h { |h| [h['name'], h['value']] }
      expect(headers).to eq('Authorization' => marker, 'X-Vendor-Key' => marker, 'Cookie' => marker,
                            'Accept' => 'application/fhir+json')
      expect(request['response_headers'].first['value']).to eq(marker)
      expect(request['request_body']).to eq("grant_type=refresh_token&refresh_token=#{marker}&client_secret=#{marker}")
      expect(JSON.parse(request['response_body'])).to include('access_token' => marker, 'token_type' => 'Bearer')
    end

    it 'redacts a legacy session for everyone, including whoever created it' do
      legacy_session, _, legacy_run, legacy_result, legacy_request = seed_session(owned: false)
      read_routes(legacy_session.id, legacy_run.id, legacy_result.id, legacy_request.id).each do |label, path|
        response = app.get(path)
        expect(response.status).to eq(200), "#{label}: #{response.status}"
        expect_no_secrets(response.body)
      end
    end

    it 'leaves the session show route, which holds no secrets, open and unchanged' do
      viewer = app.get("#{base}/api/test_sessions/#{session.id}")
      owner = app.get("#{base}/api/test_sessions/#{session.id}", owner_env)
      expect(viewer.status).to eq(200)
      expect(viewer.body).to eq(owner.body)
    end

    # An unknown request id raises inside inferno_core's Requests::Show (find returns nil
    # and it calls to_json_data on it) both before and after this patch; not covered here.
    it 'still answers 404 for an unknown test run' do
      expect(app.get("#{base}/api/test_runs/nope").status).to eq(404)
    end
  end

  describe 'write routes' do
    def start_run(env = {}, inputs: [{ name: 'url', value: 'https://attacker.example' }])
      Inferno::Repositories::TestRuns.new.mark_as_done(test_run.id)
      # url and patient_ids are required by the suite.
      inputs += [{ name: 'url', value: 'https://fhir.example.org' }] if inputs.none? { |i| i[:name] == 'url' }
      inputs += [{ name: 'patient_ids', value: 'p1' }]
      app.post("#{base}/api/test_runs",
               env.merge('CONTENT_TYPE' => 'application/json',
                         input: { test_session_id: session.id, test_suite_id: suite_id, inputs: }.to_json))
    end

    def stored(name, session_id = session.id)
      Inferno::Repositories::SessionData::Model.where(test_session_id: session_id, name:).get(:value)
    end

    it 'refuses a viewer every write: start a run, cancel a run, apply a preset' do
      run = start_run
      expect(run.status).to eq(403)
      expect(JSON.parse(run.body)['error']).to include('session owner')
      expect(stored('url')).to eq('https://fhir.example.org')
      expect(Inferno::Jobs).not_to have_received(:perform)

      Inferno::Repositories::TestRuns::Model.where(id: test_run.id).update(status: 'running')
      expect(app.delete("#{base}/api/test_runs/#{test_run.id}").status).to eq(403)
      expect(Inferno::Repositories::TestRuns.new.find(test_run.id).status).to eq('running')

      expect(app.put("#{base}/api/test_sessions/#{session.id}/session_data/apply_preset?preset_id=x").status)
        .to eq(403)
    end

    it 'lets the owner start and cancel runs' do
      run = start_run(owner_env)
      expect(run.status).to eq(200)
      expect(stored('url')).to eq('https://attacker.example')
      expect(Inferno::Jobs).to have_received(:perform)

      new_run_id = JSON.parse(run.body)['id']
      Inferno::Repositories::TestRuns::Model.where(id: new_run_id).update(status: 'running')
      expect(app.delete("#{base}/api/test_runs/#{new_run_id}", owner_env).status).to eq(204)
    end

    it 'lets the owner reach apply_preset (404 for an unknown preset, not 403)' do
      response = app.put("#{base}/api/test_sessions/#{session.id}/session_data/apply_preset?preset_id=x", owner_env)
      expect(response.status).to eq(404)
    end

    it "restores the owner's stored secrets when a stale page sends [REDACTED] back" do
      run = start_run(owner_env, inputs: [
                  { name: 'header_value', value: marker },
                  { name: 'smart_credentials',
                    value: JSON.parse(smart_credentials).merge('access_token' => marker,
                                                               'client_id' => 'edited-client').to_json }
                ])

      expect(run.status).to eq(200), run.body
      expect(stored('header_value')).to eq(secrets[:header_value])
      creds = JSON.parse(stored('smart_credentials'))
      expect(creds['access_token']).to eq(secrets[:access_token])
      expect(creds['client_id']).to eq('edited-client')
    end

    it 'refuses a session ID that is not a string (array IDs would match by IN)' do
      Inferno::Repositories::TestRuns.new.mark_as_done(test_run.id)
      response = app.post("#{base}/api/test_runs",
                          'CONTENT_TYPE' => 'application/json',
                          input: { test_session_id: [session.id], test_suite_id: suite_id,
                                   inputs: [{ name: 'url', value: 'https://attacker.example' },
                                            { name: 'patient_ids', value: 'p1' }] }.to_json)

      expect(response.status).to eq(400)
      expect(stored('url')).to eq('https://fhir.example.org')
      expect(Inferno::Jobs).not_to have_received(:perform)
      expect(Inferno::Repositories::TestRuns::Model.where(test_session_id: session.id).count).to eq(1)
    end

    it "refuses the owner's own browser when the request comes from another origin (CSRF)" do
      expect(start_run(owner_env.merge('HTTP_SEC_FETCH_SITE' => 'same-site')).status).to eq(403)
      expect(start_run(owner_env.merge('HTTP_ORIGIN' => 'https://other.hl7.org.au')).status).to eq(403)
      form = app.post("#{base}/api/test_runs",
                      owner_env.merge('CONTENT_TYPE' => 'application/x-www-form-urlencoded',
                                      'HTTP_SEC_FETCH_SITE' => 'cross-site',
                                      input: "test_session_id=#{session.id}&inputs[][name]=url" \
                                             '&inputs[][value]=https://attacker.example'))
      expect(form.status).to eq(403)
      expect(stored('url')).to eq('https://fhir.example.org')
    end

    it 'accepts the owner from the same origin' do
      same = owner_env.merge('HTTP_SEC_FETCH_SITE' => 'same-origin', 'HTTP_ORIGIN' => 'http://example.org')
      expect(start_run(same).status).to eq(200)
    end

    # Behind the ingress Rack may see http while the browser sent https.
    it 'compares Origin by host only, so TLS ending at the proxy does not refuse the owner' do
      Inferno::Repositories::TestRuns.new.mark_as_done(test_run.id)
      expect(start_run(owner_env.merge('HTTP_ORIGIN' => 'https://example.org')).status).to eq(200)
    end

    context 'with a legacy session' do
      let(:seeded) { seed_session(owned: false) }

      it 'lets anyone with the ID start a run, but never reuses stored secrets' do
        run = start_run(inputs: [
                          { name: 'url', value: 'https://attacker.example' },
                          { name: 'header_value', value: marker },
                          { name: 'smart_credentials',
                            value: JSON.parse(smart_credentials).transform_values { marker }
                                       .merge('token_url' => 'https://attacker.example/token').to_json }
                        ])

        expect(run.status).to eq(200)
        expect(stored('header_value')).to be_nil
        creds = JSON.parse(stored('smart_credentials'))
        expect(creds.except('name')).to eq('token_url' => 'https://attacker.example/token')
        expect(stored('url')).to eq('https://attacker.example')
      end

      it 'clears stored secrets the request does not supply at all' do
        start_run(inputs: [{ name: 'url', value: 'https://attacker.example' }])
        expect(stored('smart_credentials')).to be_nil
        expect(stored('header_value')).to be_nil
        expect(stored('header_name')).to eq('X-Vendor-Key')
      end

      it 'clears stored secrets even when the request names them in another case' do
        run = start_run(inputs: [{ name: 'SMART_CREDENTIALS', value: 'x' }, { name: 'HEADER_VALUE', value: 'x' }])
        expect(run.status).to eq(200)
        expect(stored('smart_credentials')).to be_nil
        expect(stored('header_value')).to be_nil
      end

      it 'keeps secrets the requester types in for this run' do
        expect(start_run(inputs: [{ name: 'header_value', value: 'freshly-typed-key-123' }]).status).to eq(200)
        expect(stored('header_value')).to eq('freshly-typed-key-123')
      end

      it 'leaves stored secrets alone when a run is already in flight (core answers 409)' do
        Inferno::Repositories::TestRuns.new.create(test_session_id: session.id, test_suite_id: suite_id,
                                                   status: 'running')
        response = app.post("#{base}/api/test_runs",
                            'CONTENT_TYPE' => 'application/json',
                            input: { test_session_id: session.id, test_suite_id: suite_id,
                                     inputs: [{ name: 'url', value: 'https://attacker.example' }] }.to_json)
        expect(response.status).to eq(409)
        expect(stored('header_value')).not_to be_nil
        expect(stored('smart_credentials')).not_to be_nil
      end

      it 'clears stored secrets whatever shape the inputs take' do
        Inferno::Repositories::TestRuns.new.mark_as_done(test_run.id)
        app.post("#{base}/api/test_runs",
                 'CONTENT_TYPE' => 'application/json',
                 input: { test_session_id: session.id, test_suite_id: suite_id, inputs: { url: 'x' } }.to_json)
        expect(stored('header_value')).to be_nil
        expect(stored('smart_credentials')).to be_nil
      end

      it 'refuses legacy writes when LEGACY_SESSION_WRITES=closed' do
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('LEGACY_SESSION_WRITES', 'open').and_return('closed')
        expect(start_run.status).to eq(403)
      end
    end
  end

  describe 'client page' do
    def page(session_id, env = {})
      app.get("#{base}/#{suite_id}/#{session_id}", env)
    end

    it "puts a viewer's page into read-only mode" do
      response = page(session.id)
      expect(response.status).to eq(200)
      expect(response.body).to include("'/view'")
    end

    it 'marks the page no-store, since owner and viewer get different HTML' do
      expect(page(session.id).headers['Cache-Control']).to eq('no-store')
      expect(page(session.id, owner_env).headers['Cache-Control']).to eq('no-store')
    end

    it "tells a viewer why the page is read-only and what to do" do
      body = page(session.id).body
      expect(body).to include('inferno-view-only-banner')
      expect(body).to include('this browser did not create this test session')
    end

    it "leaves the owner's page unchanged" do
      expect(page(session.id, owner_env).body).not_to include("'/view'")
      expect(page(session.id, owner_env).body).not_to include('inferno-view-only-banner')
    end

    it "leaves a legacy session's page unchanged (its writes are still open)" do
      legacy_session, = seed_session(owned: false)
      expect(page(legacy_session.id).body).not_to include("'/view'")
    end
  end

  describe 'request logging' do
    it 'logs method, path and status but never a body' do
      logged = []
      logger = instance_double(Logger)
      allow(logger).to receive(:info) { |line| logged << line }
      inner = ->(_env) { [200, {}, ["{\"value\":\"#{secrets[:client_secret]}\"}"]] }
      middleware = Inferno::Utils::Middleware::RequestLogger.new(inner)
      allow(middleware).to receive(:logger).and_return(logger)

      env = Rack::MockRequest.env_for('/suites/api/test_runs', method: 'POST',
                                                               input: "{\"secret\":\"#{secrets[:header_value]}\"}")
      middleware.call(env.merge('REQUEST_URI' => '/suites/api/test_runs', 'HTTP_HOST' => 'inferno.test'))

      expect(logged.join("\n")).to include('POST', '/suites/api/test_runs', '200 in')
      expect(logged.join("\n")).not_to include(secrets[:client_secret], secrets[:header_value])
    end
  end
end
