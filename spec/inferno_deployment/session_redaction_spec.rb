# Unit cases for the redactor behind docs/session-access-control.md, "What is redacted".
# Route-level behaviour is in session_access_routes_spec.rb.
require_relative '../../lib/inferno_platform_template/session_redaction'

RSpec.describe InfernoPlatformTemplate::SessionRedaction do
  let(:marker) { described_class::MARKER }

  it 'redacts the secret fields of an auth_info input, including a private JWKS' do
    auth = { auth_type: 'backend_services', client_id: 'cid', jwks: '{"keys":[{"d":"private-part"}]}',
             access_token: 'tok-1234567890' }.to_json
    redactor = described_class.new(input_types: { 'my_auth' => 'auth_info' })
    redacted = JSON.parse(redactor.redact([{ 'name' => 'my_auth', 'value' => auth }]).first['value'])

    expect(redacted).to include('client_id' => 'cid', 'jwks' => marker, 'access_token' => marker)
  end

  it 'scrubs a stored bearer token wherever it is echoed, with or without the scheme' do
    redactor = described_class.new(session_data: [{ 'name' => 'header_value', 'value' => 'Bearer abcdef123456' }])
    payload = { 'messages' => [{ 'type' => 'error', 'message' => 'Server rejected token abcdef123456' }] }

    expect(redactor.redact(payload).to_json).not_to include('abcdef123456')
  end

  it 'redacts the header the session names in header_name, whatever it is called' do
    redactor = described_class.new(session_data: [{ 'name' => 'header_name', 'value' => 'X-Tenant' }])
    headers = [{ 'name' => 'X-Tenant', 'value' => 'tenant-secret' }, { 'name' => 'Accept', 'value' => 'a/b' }]

    expect(redactor.redact(headers).map { |h| h['value'] }).to eq([marker, 'a/b'])
  end

  it 'does not scrub short values that would collide with ordinary text' do
    redactor = described_class.new(session_data: [{ 'name' => 'header_value', 'value' => 'abc' }])
    expect(redactor.redact({ 'result_message' => 'abc def' })['result_message']).to eq('abc def')
  end

  it 'leaves ordinary inputs and bodies alone' do
    redactor = described_class.new
    payload = [{ 'name' => 'patient_ids', 'value' => 'p1,p2' },
               { 'request_body' => '{"resourceType":"Patient","id":"p1"}' }]

    expect(redactor.redact(payload)).to eq(payload)
  end

  describe 'shapes found in the adversarial review' do
    let(:redactor) { described_class.new }

    it 'redacts a form body with a trailing newline' do
      body = redactor.redact([{ 'request_body' => "grant_type=client_credentials&client_secret=s3cr3t-value\n" }])
      expect(body.first['request_body']).to eq("grant_type=client_credentials&client_secret=#{marker}")
    end

    it 'redacts secret-looking query parameters and URL userinfo' do
      url = redactor.redact([{ 'url' => 'https://user:pa55word@fhir.example.org/Patient?token=t0k&apikey=k&_id=1' }])
      expect(url.first['url']).to eq("https://#{marker}@fhir.example.org/Patient?token=#{marker}&apikey=#{marker}&_id=1")
    end

    it 'scrubs URL-encoded copies of a known secret' do
      scrubber = described_class.new(session_data: [{ 'name' => 'header_value', 'value' => 'abc+/=secret-123' }])
      out = scrubber.redact({ 'url' => 'https://x.example/cb?state=abc%2B%2F%3Dsecret-123' })
      expect(out['url']).not_to include('abc%2B%2F%3Dsecret-123')
    end

    it 'matches secret keys whatever their case' do
      out = redactor.redact([{ 'response_body' => '{"Access_Token":"tok-abcdefgh","expires_in":60}' }])
      expect(JSON.parse(out.first['response_body'])).to eq('Access_Token' => marker, 'expires_in' => 60)
    end

    it 'redacts secret fields inside a top-level JSON array value' do
      io = redactor.redact_io_value('bundle', 'textarea', '[{"client_secret":"cs-abcdefgh"}]')
      expect(io).not_to include('cs-abcdefgh')
    end

    it 'scrubs a secret holding JSON-escapable characters from a JSON copy in another output' do
      pem = "-----BEGIN KEY-----\nab\"cd&<ef>\n-----END KEY-----"
      scrubber = described_class.new(session_data: [{ 'name' => 'private_key', 'value' => pem }])
      dump = { 'pem' => pem }.to_json
      out = scrubber.redact([{ 'outputs' => [{ 'name' => 'dump', 'value' => dump }] }]).to_json
      expect(out).not_to include('ab\\"cd')
      expect(out).not_to include('ab"cd')
      expect(scrubber.redact_io_value('dump', 'text', dump)).not_to include('ab\\"cd')
    end

    it 'redacts a form body with internal whitespace and scrubs the secret it learnt there' do
      out = redactor.redact([{ 'request_body' => "a=1&client_secret=form-secret-01\n&x=2 3",
                               'response_body' => '{"error":"bad secret form-secret-01"}' }]).first
      expect(out['request_body']).not_to include('form-secret-01')
      expect(out['response_body']).not_to include('form-secret-01')
    end

    it 'redacts tokens in a URL fragment and an auth code in a Location header' do
      out = redactor.redact([{ 'url' => 'https://app.example/cb#access_token=frag-token-01&state=s',
                               'response_headers' => [{ 'name' => 'Location',
                                                        'value' => 'https://app.example/cb?code=auth-code-01&state=s' }] }]).first
      expect(out['url']).to eq("https://app.example/cb#access_token=#{marker}&state=s")
      expect(out['response_headers'].first['value']).to eq("https://app.example/cb?code=#{marker}&state=s")
    end

    it 'leaves FHIR code searches readable, in URLs and in messages that echo them' do
      url = 'https://fhir.example.org/Observation?code=http://loinc.org|8867-4&patient=p1'
      out = redactor.redact([{ 'url' => url, 'messages' => [{ 'message' => "No match for code=#{url}" }] }]).first
      expect(out['url']).to eq(url)
      expect(out['messages'].first['message']).to include('8867-4')
    end

    it 'caps the values learnt from one payload, so a large read stays fast' do
      requests = Array.new(5000) { |i| { 'request_body' => "token=learnt-token-value-#{i}" } }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      redactor.redact([{ 'requests' => requests, 'message' => 'x' * 200_000 }])
      expect(redactor.secrets.size).to be <= described_class::MAX_SECRETS
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
    end

    it 'leaves FHIR search parameters that merely contain auth or token alone' do
      url = 'https://fhir.example.org/Observation?author=Practitioner/1&authoredon=2024&_page_token=abc'
      expect(redactor.redact([{ 'url' => url }]).first['url']).to eq(url)
    end

    it 'never scrubs identifying fields, even when a secret equals one' do
      scrubber = described_class.new(session_data: [{ 'name' => 'header_value', 'value' => 'au_core_v300_preview1' }])
      out = scrubber.redact([{ 'test_suite_id' => 'au_core_v300_preview1', 'id' => 'r1' }]).first
      expect(out['test_suite_id']).to eq('au_core_v300_preview1')
    end

    it 'redacts an X-Auth style header' do
      out = redactor.redact([{ 'name' => 'X-Auth', 'value' => 'auth-value-123' }])
      expect(out.first['value']).to eq(marker)
    end
  end

  it 'recognises the marker inside strings, hashes and arrays' do
    expect(described_class.marker?(marker)).to be(true)
    expect(described_class.marker?({ 'a' => marker })).to be(true)
    expect(described_class.marker?(['x'])).to be(false)
  end
end
