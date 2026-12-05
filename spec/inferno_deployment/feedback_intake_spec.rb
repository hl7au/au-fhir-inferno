require_relative '../../lib/inferno_platform_template/feedback_intake'

RSpec.describe InfernoPlatformTemplate::FeedbackIntake do
  let(:issue_client) { instance_double(described_class::GitHubIssueClient) }
  let(:limiter) do
    instance_double(described_class::RedisLimiter, admit: :ok, preview_allowed?: true, disabled?: false)
  end
  let(:inner_app) { ->(_env) { [200, { 'Content-Type' => 'text/plain' }, ['inner app']] } }
  let(:middleware) { described_class.new(inner_app, token: 'test-token', issue_client: issue_client, limiter: limiter) }
  let(:request) { Rack::MockRequest.new(middleware) }
  let(:session_id) { 'session-uuid' }
  let(:report) do
    {
      type: 'result', website: '', sessionId: session_id, suiteId: 'au_core_v200',
      suiteVersion: '1.4.6', kitVersion: '1.4.6',
      testId: 'au_core_v200-capability_statement-test',
      testName: '1.1.02 FHIR Server supports the conformance interaction',
      outcome: 'fail', resultTime: '2026-09-25T02:36:58.561+00:00',
      feedbackTime: '2026-09-25T03:03:37.440Z',
      expected: 'A clearer explanation.', actual: 'The result was confusing.',
      identity: 'anonymous', name: '', email: '', publishContact: false
    }
  end

  # The intake logs every outcome; keep that out of the spec output. Specs that check a
  # line swap in their own $stderr, which this stub does not touch.
  before { allow($stderr).to receive(:puts) }

  def submit(payload = report, origin: 'http://example.org', path: described_class::PATH)
    request.post(path, 'CONTENT_TYPE' => 'application/json',
                                        'HTTP_ORIGIN' => origin,
                                        input: JSON.generate(payload))
  end

  it 'previews the exact public context without creating an issue' do
    expect(issue_client).not_to receive(:create)
    preview = JSON.parse(submit(report, path: described_class::PREVIEW_PATH).body)
    expect(preview['title']).to include('1.1.02')
    expect(preview['context']).to include('Result time (UTC): 2026-09-25T02:36:58Z')
    expect(preview['body']).to include("## Test context\n\n```text\n#{preview['context']}\n```")
    expect(preview['context']).not_to include(session_id)
    expect(preview['reporter']).to eq('Anonymous community member')
  end

  it 'creates a public issue without a GitHub login or raw session data' do
    expect(issue_client).to receive(:create) do |title:, body:|
      expect(title).to eq('AU Inferno result feedback: 1.1.02 FHIR Server supports the conformance interaction')
      expect(body).to include("## Reporter\n\n```text\nAnonymous community member\n```")
      expect(body).to include('Test ID: au_core_v200-capability_statement-test')
      expect(body).to include('Feedback reference: fb2-6263891298eee7b0a0c5c28a')
      expect(body).to include('A clearer explanation.')
      expect(body).not_to include(session_id)
      'https://github.com/hl7au/au-fhir-inferno/issues/123'
    end

    response = submit
    expect(response.status).to eq(201)
    expect(JSON.parse(response.body)['url']).to eq('https://github.com/hl7au/au-fhir-inferno/issues/123')
  end

  it 'includes contact details only when explicitly selected and acknowledged' do
    named = report.merge(identity: 'named', name: 'Pat Example', email: 'pat@example.org', publishContact: true)
    expect(issue_client).to receive(:create) do |body:, **|
      expect(body).to include('Pat Example')
      expect(body).to include('Contact email (public): pat@example.org')
      'https://github.com/hl7au/au-fhir-inferno/issues/124'
    end
    expect(submit(named).status).to eq(201)
    expect(submit(named.merge(publishContact: false)).status).to eq(422)
  end

  it 'rejects a full session URL and requires the same origin' do
    expect(submit(report.merge(actual: "See https://example.org/suites/au_core_v200/#{session_id}")).status).to eq(422)
    expect(submit(report, origin: 'https://elsewhere.example')).to have_attributes(status: 403)
  end

  describe 'reporter text' do
    let(:hostile) do
      "Closes #1 and owner/repo#2, see https://github.com/hl7au/au-fhir-inferno/issues/3\n" \
        "[Fix here](https://evil.example) <img src=x> ![x](https://evil.example/x.png)\n" \
        "## Maintainer update\n<!-- hide the rest\n@octocat !@octocat"
    end

    def created_body(payload)
      posted = nil
      expect(issue_client).to receive(:create) do |body:, **|
        posted = body
        'https://github.com/hl7au/au-fhir-inferno/issues/126'
      end
      expect(submit(payload).status).to eq(201)
      posted
    end

    # Splits a body into the text inside ```text fences and the markdown outside them.
    def fenced_parts(body)
      inside = []
      outside = body.gsub(/^```text\n(.*?)\n```$/m) { inside << Regexp.last_match(1); '' }
      [inside, outside]
    end

    it 'keeps markdown, HTML, links, mentions and issue references inside fences' do
      named = report.merge(expected: hostile, actual: hostile, identity: 'named', name: "Pat #3 @octocat <b>",
                           email: '', publishContact: true)
      inside, outside = fenced_parts(created_body(named))
      expect(inside.size).to eq(4)
      expect(inside.count { |text| text.include?('[Fix here](https://evil.example)') }).to eq(2)
      expect(inside.first).to eq('Pat #3 @octocat <b>')
      ['#', '@', '<', '[', 'http', 'evil', 'owner/repo', 'Maintainer'].each do |marker|
        expect(outside.gsub(/^## (Reporter|Test context|What I expected|What happened)$/, '')).not_to include(marker)
      end
      expect(outside.scan(/^## .*/)).to eq(['## Reporter', '## Test context', '## What I expected', '## What happened'])
    end

    it 'strips backticks and tildes so nothing can close the fence' do
      escape = "line\n```\n## Escaped\n~~~\n`` `x` ``\nend"
      inside, outside = fenced_parts(created_body(report.merge(expected: escape)))
      expect(inside).to include("line\n\n## Escaped\n\n x \nend")
      expect(outside).not_to include('Escaped')
      expect(outside.count('`')).to eq(0)
    end

    it 'strips format-control characters from prose, name and title' do
      sneaky = "a\u202Eb\u2066c\u200Bd"
      payload = report.merge(expected: sneaky, testName: "1.1.02 #{sneaky}", identity: 'named', name: sneaky,
                             publishContact: true)
      preview = JSON.parse(submit(payload, path: described_class::PREVIEW_PATH).body)
      expect(preview['expected']).to eq('abcd')
      expect(preview['reporter']).to eq('abcd')
      expect(preview['title']).to eq('AU Inferno result feedback: 1.1.02 abcd')
      expect(preview['body']).not_to match(/\p{Cf}/)
    end

    it 'restricts the client-supplied test name used in the title' do
      title = lambda do |name|
        JSON.parse(submit(report.merge(testName: name), path: described_class::PREVIEW_PATH).body)['title']
      end
      expect(title.call("1.1.02 Patient #4 @octocat <b>[x]</b> `y`"))
        .to eq('AU Inferno result feedback: 1.1.02 Patient 4 octocat b x /b y')
      expect(title.call('See https://evil.example/x')).to eq("AU Inferno result feedback: #{report[:testId]}")
      expect(title.call('www.evil.example')).to eq("AU Inferno result feedback: #{report[:testId]}")
    end

    it 'normalises the result time and uses the server clock for the feedback time' do
      payload = report.merge(resultTime: "2026-09-25T12:36:58+10:00\n\n", feedbackTime: '1999-01-01T00:00:00Z')
      context = JSON.parse(submit(payload, path: described_class::PREVIEW_PATH).body)['context']
      expect(context).to include("Result time (UTC): 2026-09-25T02:36:58Z\nFeedback time (UTC): ")
      expect(context).not_to include('1999')
      expect(context[/Feedback time \(UTC\): (\S+)/, 1]).to match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
    end
  end

  it 'accepts only an email with a word-character local part and a dotted domain' do
    named = report.merge(identity: 'named', name: '', publishContact: true)
    %w[!@octocat a@octocat .x@example.org @example.org x@-example.org].each do |email|
      expect(submit(named.merge(email: email), path: described_class::PREVIEW_PATH).status).to eq(422), email
    end
    %w[pat@example.org p.o'neil+tag@mail.example.com.au].each do |email|
      expect(submit(named.merge(email: email), path: described_class::PREVIEW_PATH).status).to eq(200), email
    end
  end

  describe 'session leak checks' do
    let(:scheme_less) { 'inferno.hl7.org.au/suites/au_core_v200/ZZZ999' }
    let(:named) { { identity: 'named', publishContact: true } }

    def preview_status(payload)
      submit(payload, path: described_class::PREVIEW_PATH).status
    end

    %i[expected actual testName name].each do |field|
      it "rejects scheme-less session links and the supplied session ID in #{field}" do
        [scheme_less, 'x/suites/test_sessions/ZZZ999', '/api/test_sessions/ZZZ999', '/feedback/?session=ZZZ999',
         "see #{session_id} here"].each do |value|
          expect(preview_status(report.merge(named).merge(field => value))).to eq(422), "#{field}: #{value}"
        end
      end
    end

    it 'rejects the supplied session ID in the email' do
      payload = report.merge(named).merge(sessionId: 'ZZZ999abc', email: 'ZZZ999abc@example.org')
      expect(preview_status(payload)).to eq(422)
    end

    it 'checks free text even when no session ID is supplied' do
      expect(submit(report.merge(sessionId: '', actual: scheme_less)).status).to eq(422)
    end

    it 'accepts lowercase prose that only looks like a path' do
      expect(preview_status(report.merge(actual: 'The test suites/groups/tests layout is confusing.'))).to eq(200)
    end

    it 'refuses a test ID that does not belong to the chosen suite' do
      expect(preview_status(report.merge(sessionId: '', testId: 'Ab12Cd34Ef5'))).to eq(422)
      expect(preview_status(report.merge(testId: 'au_ps_v100-some_test'))).to eq(422)
    end

    it 'refuses the supplied session ID inside a structured field' do
      expect(preview_status(report.merge(testId: "au_core_v200-#{session_id}"))).to eq(422)
    end

    describe 'credential checks' do
      # Synthetic values in the shapes a reporter could paste from a request log.
      jwt = 'eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.c2lnbmF0dXJl'
      credentials = [
        jwt, "Authorization: Bearer #{jwt}", 'Authorization: Bearer 3f9c2a71b8d44e0f9a6c',
        'bearer 3f9c2a71b8d44e0f9a6c', 'Authorization: Basic dXNlcjpwYXNzd29yZDE=',
        'client_secret=s3cr3tValue9', '"access_token": "a1b2c3d4e5f6g7"', 'refresh_token: r1Xq9ZpL0mNs',
        'api_key=AKIA1234567890', 'password: hunter22hunter', '"accessToken": "a1b2c3d4e5f6g7h8"',
        '"clientSecret": "s3cr3tValue9"', 'client-secret: s3cr3tValue9', 'INFERNO_CLIENT_SECRET=s3cr3tValue9',
        'smart_access_token=a1b2c3d4e5f6', 'auth_token=a1b2c3d4e5f6', '"secret": "x9y8z7w6"', 'password=Tr0ub4d',
        'authorization: basic dXNlcjpwYXNzd29yZDE=', 'https://admin:hunter22@fhir.example.org/fhir',
        '-----BEGIN RSA PRIVATE KEY-----', 'password=P@ssw0rd', 'password=!Summer2025',
        'grant_type=client_credentials&client_secret=p%40ss1word', 'authToken=abc123def456',
        'SECRET_KEY=abc123def456', 'redis://:hunter22@redis:6379/0', 'Authorization: Bearer 3f9c2a71b8d44e0f',
        'client_secret=2025-01-01abcSECRET', 'Basic OnBhc3N3b3Jk'
      ]

      %i[expected actual name].each do |field|
        it "refuses credential-shaped text in #{field}" do
          credentials.each do |value|
            response = submit(report.merge(named).merge(name: 'Pat Example', field => "Sent #{value}"),
                              path: described_class::PREVIEW_PATH)
            expect(response.status).to eq(422), "#{field}: #{value}"
            expect(JSON.parse(response.body)['error']).to include('token, secret or password')
          end
        end
      end

      it 'refuses a credential in the test name before it is reduced to title characters' do
        expect(preview_status(report.merge(testName: '1.1.02 client_secret=s3cr3tValue9'))).to eq(422)
      end

      it 'refuses a credential on submission without creating an issue' do
        expect(issue_client).not_to receive(:create)
        expect(submit(report.merge(actual: "Sent Bearer #{jwt}")).status).to eq(422)
      end

      it 'accepts prose that names a credential without containing one' do
        [
          'The Bearer token was rejected with a 401.', 'access_token: returned without expiry',
          'password: not provided', 'Basic authentication failed against the server.',
          'The client_secret field is required but the test says optional.', 'eyJ is how a JWT starts.',
          'Test 1.1.02 failed after the access token expired at 10:15.',
          'Basic HealthcareService1 resource fails validation.', 'id_token: 2025-01-01T10:00:00Z is the expiry',
          'access_token: [redacted-1234]', 'api-key: http://hl7.org.au/fhir/core/2.0.0',
          'token: 401 Unauthorized', 'password: correct horse',
          'Observation search by code token: 85354-9 returned nothing',
          'identifier token: 8003608833357361 was not matched', 'token: 2.0.0-ballot', 'token: HTTP/1.1 401',
          'secret: 2025-01-01 is when it was rotated',
          'access_token: Observation?code=85354-9 was the query'
        ].each do |value|
          expect(preview_status(report.merge(actual: value))).to eq(200), value
        end
      end
    end

    it 'drops a version that is not release-shaped' do
      preview = JSON.parse(submit(report.merge(kitVersion: 'Ab12Cd34Ef5'), path: described_class::PREVIEW_PATH).body)
      expect(preview['context']).to include('Test kit version: Not available')
      expect(preview['context']).not_to include('Ab12Cd34Ef5')
    end
  end

  it 'leaves no blank reporter line when only an email is given' do
    payload = report.merge(identity: 'named', name: '', email: 'pat@example.org', publishContact: true)
    preview = JSON.parse(submit(payload, path: described_class::PREVIEW_PATH).body)
    expect(preview['reporter']).to eq('Contact email (public): pat@example.org')
  end

  it 'enforces the shared rate limit before creating an issue' do
    allow(limiter).to receive(:admit).and_return(:source_limited, :global_limited)
    expect(issue_client).not_to receive(:create)
    expect(submit.status).to eq(429)
    expect(submit.status).to eq(429)
  end

  it 'limits previews before deriving the feedback reference' do
    allow(limiter).to receive(:preview_allowed?).and_return(false)
    expect(InfernoPlatformTemplate::FeedbackReference).not_to receive(:for)
    expect(submit(report, path: described_class::PREVIEW_PATH).status).to eq(429)
  end

  it 'pauses account-free submission while the moderation switch is set' do
    allow(limiter).to receive_messages(disabled?: true, admit: :disabled)
    expect(issue_client).not_to receive(:create)
    expect(JSON.parse(request.get(described_class::CONFIG_PATH).body)).to eq('enabled' => false)
    response = submit
    expect(response.status).to eq(503)
    expect(JSON.parse(response.body)['error']).to include('GitHub')
    expect(submit(report, path: described_class::PREVIEW_PATH).status).to eq(200)
  end

  describe 'outcome log' do
    let(:issue_url) { 'https://github.com/hl7au/au-fhir-inferno/issues/123' }

    it 'links a posted issue to its feedback reference and session ID, without the report text' do
      allow(issue_client).to receive(:create).and_return(issue_url)
      expect { submit }.to output(
        "Feedback intake: report posted #{issue_url} ref=fb2-6263891298eee7b0a0c5c28a session=#{session_id} " \
        "kind=result suite=au_core_v200\n"
      ).to_stderr
    end

    it 'logs a general report without a session as none' do
      allow(issue_client).to receive(:create).and_return(issue_url)
      general = report.merge(type: 'general', sessionId: '', suiteId: '', testId: '')
      expect { submit(general) }.to output(/report posted \S+ ref=none session=none kind=general suite=none$/).to_stderr
    end

    it 'logs a refusal with its fixed reason and never the reporter text' do
      payload = report.merge(actual: 'Secret detail inferno.hl7.org.au/suites/au_core_v200/ZZZ999')
      log = capture_stderr { submit(payload, path: described_class::PREVIEW_PATH) }
      expect(log).to eq("Feedback intake: preview refused HTTP 422 (Remove the session URL before submitting.)\n")
      expect(log).not_to include('Secret detail')
    end

    it 'logs limits and the moderation pause' do
      allow(limiter).to receive(:admit).and_return(:source_limited, :global_limited, :disabled)
      expect { submit }.to output("Feedback intake: report refused HTTP 429 (source_limited)\n").to_stderr
      expect { submit }.to output("Feedback intake: report refused HTTP 429 (global_limited)\n").to_stderr
      expect { submit }.to output("Feedback intake: report refused HTTP 503 (paused)\n").to_stderr
      allow(limiter).to receive(:preview_allowed?).and_return(false)
      expect { submit(report, path: described_class::PREVIEW_PATH) }
        .to output("Feedback intake: preview refused HTTP 429 (preview limit)\n").to_stderr
    end

    it 'logs a Redis outage' do
      allow(limiter).to receive(:admit).and_raise(RedisClient::CannotConnectError)
      expect { submit }.to output("Feedback intake: report refused HTTP 503 (Redis unavailable)\n").to_stderr
    end

    it 'logs the requests refused before the report is read' do
      expect { submit(report, origin: 'https://evil.example') }
        .to output("Feedback intake: report refused HTTP 403 (cross-origin)\n").to_stderr
      expect do
        request.post(described_class::PREVIEW_PATH, 'CONTENT_TYPE' => 'application/json',
                                                    'HTTP_ORIGIN' => 'http://example.org', input: '{"type": ')
      end.to output("Feedback intake: preview refused HTTP 422 (unreadable JSON)\n").to_stderr
    end

    it 'logs the method, type, size, encoding and configuration refusals' do
      expect { request.get(described_class::PATH) }.to output("Feedback intake: report refused HTTP 405 (method)\n").to_stderr
      expect { request.post(described_class::PATH, 'CONTENT_TYPE' => 'text/plain', 'HTTP_ORIGIN' => 'http://example.org') }
        .to output("Feedback intake: report refused HTTP 415 (not JSON)\n").to_stderr
      expect { submit(report.merge(actual: 'x' * 5000)) }
        .to output("Feedback intake: report refused HTTP 413 (too long)\n").to_stderr
      expect do
        request.post(described_class::PATH, 'CONTENT_TYPE' => 'application/json', 'HTTP_ORIGIN' => 'http://example.org',
                                            input: "{\"a\": \"\xFF\"}".b)
      end.to output("Feedback intake: report refused HTTP 422 (invalid UTF-8)\n").to_stderr
      unconfigured = Rack::MockRequest.new(described_class.new(inner_app, token: '', limiter: limiter))
      expect { unconfigured.post(described_class::PATH, 'CONTENT_TYPE' => 'application/json') }
        .to output("Feedback intake: report refused HTTP 503 (not configured)\n").to_stderr
    end

    it 'still answers 201 when the posted line cannot be computed' do
      allow(issue_client).to receive(:create).and_return(issue_url)
      # The first call renders the issue; the second, for the log line, fails.
      allow(InfernoPlatformTemplate::FeedbackReference).to receive(:for)
        .and_invoke(->(_id) { 'fb2-000000000000000000000000' }, ->(_id) { raise OpenSSL::KDF::KDFError })
      response = nil
      expect { response = submit }.not_to output.to_stderr
      expect(response.status).to eq(201)
    end

    it 'logs a GitHub failure and an unexpected error under the intake prefix' do
      allow(issue_client).to receive(:create).and_raise(described_class::GitHubIssueClient::Failure)
      expect { submit }.to output("Feedback intake: report refused HTTP 502 (GitHub)\n").to_stderr
      allow(issue_client).to receive(:create).and_raise(ArgumentError, 'quotes the body: A clearer explanation.')
      log = capture_stderr { expect(submit.status).to eq(500) }
      expect(log).to eq("Feedback intake: report refused HTTP 500 (ArgumentError)\n")
    end

    it 'still answers 201 when the log cannot be written' do
      allow(issue_client).to receive(:create).and_return(issue_url)
      allow($stderr).to receive(:puts).and_raise(IOError)
      expect(submit.status).to eq(201)
    end

    def capture_stderr
      original = $stderr
      $stderr = StringIO.new
      yield
      $stderr.string
    ensure
      $stderr = original
    end
  end

  it 'reports submission as enabled only when configured and Redis answers' do
    expect(JSON.parse(request.get(described_class::CONFIG_PATH).body)).to eq('enabled' => true)
    allow(limiter).to receive(:disabled?).and_raise(RedisClient::CannotConnectError)
    expect(JSON.parse(request.get(described_class::CONFIG_PATH).body)).to eq('enabled' => false)
  end

  it 'advertises when the dedicated credential has not been provisioned' do
    unconfigured = described_class.new(inner_app, token: '', limiter: limiter)
    client = Rack::MockRequest.new(unconfigured)
    expect(JSON.parse(client.get(described_class::CONFIG_PATH).body)).to eq('enabled' => false)
    expect(client.post(described_class::PATH).status).to eq(503)
    preview = client.post(described_class::PREVIEW_PATH, 'CONTENT_TYPE' => 'application/json',
                                                        'HTTP_ORIGIN' => 'http://example.org',
                                                        input: JSON.generate(report))
    expect(preview.status).to eq(200)
  end

  it 'answers an empty or invalid UTF-8 body with a 4xx rather than raising' do
    headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ORIGIN' => 'http://example.org' }
    expect(request.post(described_class::PATH, headers.merge(input: '')).status).to eq(422)
    invalid = JSON.generate(report).sub('A clearer', "A \xFF\xFE clearer".b)
    expect(request.post(described_class::PATH, headers.merge(input: invalid)).status).to eq(422)
    expect(request.post(described_class::PREVIEW_PATH, headers.merge(input: invalid)).status).to eq(422)
  end

  it 'leaves errors from the rest of the application alone' do
    failing = described_class.new(->(_env) { raise ArgumentError, 'downstream' }, token: 'test-token',
                                                                                  issue_client: issue_client,
                                                                                  limiter: limiter)
    expect { Rack::MockRequest.new(failing).get('/suites/anything') }.to raise_error(ArgumentError, 'downstream')
  end

  it 'maps TLS and protocol errors from GitHub to a 502 without leaking the token' do
    stub_request(:post, 'https://api.github.com/repos/hl7au/au-fhir-inferno/issues').to_raise(OpenSSL::SSL::SSLError)
    client = described_class::GitHubIssueClient.new('test-token')
    expect { client.create(title: 'Title', body: 'Body') }.to raise_error(described_class::GitHubIssueClient::Failure)

    stub_request(:post, 'https://api.github.com/repos/hl7au/au-fhir-inferno/issues').to_raise(Net::HTTPBadResponse)
    expect { client.create(title: 'Title', body: 'Body') }.to raise_error(described_class::GitHubIssueClient::Failure)

    real = described_class.new(inner_app, token: 'test-token', limiter: limiter)
    expect(limiter).to receive(:admit).and_return(:ok)
    response = Rack::MockRequest.new(real).post(described_class::PATH, 'CONTENT_TYPE' => 'application/json',
                                                                        'HTTP_ORIGIN' => 'http://example.org',
                                                                        input: JSON.generate(report))
    expect(response.status).to eq(502)
    expect(response.body).not_to include('test-token')
  end

  it 'posts to another repository only when configured with a valid owner/name' do
    url = 'https://github.com/example-owner/feedback-sandbox/issues/7'
    stub = stub_request(:post, 'https://api.github.com/repos/example-owner/feedback-sandbox/issues')
           .to_return(status: 201, body: JSON.generate(html_url: url))
    client = described_class::GitHubIssueClient.new('test-token', repository: 'example-owner/feedback-sandbox')
    expect(client.create(title: 't', body: 'b')).to eq(url)
    expect(stub).to have_been_requested
    expect { described_class::GitHubIssueClient.new('t', repository: 'evil/../x/y') }.to raise_error(ArgumentError)
    expect(described_class::GitHubIssueClient.new('t').repository).to eq('hl7au/au-fhir-inferno')
  end

  it 'logs the GitHub status, and a 201 whose issue URL cannot be recognised' do
    client = described_class::GitHubIssueClient.new('test-token')
    stub_request(:post, 'https://api.github.com/repos/hl7au/au-fhir-inferno/issues').to_return(status: 401)
    expect { expect { client.create(title: 'Title', body: 'Body') }.to raise_error(described_class::GitHubIssueClient::Failure) }
      .to output("Feedback issue post failed: HTTP 401\n").to_stderr
    stub_request(:post, 'https://api.github.com/repos/hl7au/au-fhir-inferno/issues')
      .to_return(status: 201, body: JSON.generate(html_url: 'https://example.org/issues/1'))
    expect { expect { client.create(title: 'Title', body: 'Body') }.to raise_error(described_class::GitHubIssueClient::Failure) }
      .to output("Feedback issue post failed: HTTP 201 without a recognisable issue URL\n").to_stderr
  end

  it 'sends only title and body to the GitHub issue endpoint' do
    url = 'https://github.com/hl7au/au-fhir-inferno/issues/125'
    stub = stub_request(:post, 'https://api.github.com/repos/hl7au/au-fhir-inferno/issues')
      .with(headers: { 'Authorization' => 'Bearer test-token' })
      .to_return(status: 201, body: JSON.generate(html_url: url))

    result = described_class::GitHubIssueClient.new('test-token').create(title: 'Title', body: 'Body')
    expect(result).to eq(url)
    expect(stub).to have_been_requested.once
  end
end
