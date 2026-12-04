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
