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

  it 'recognises the marker inside strings, hashes and arrays' do
    expect(described_class.marker?(marker)).to be(true)
    expect(described_class.marker?({ 'a' => marker })).to be(true)
    expect(described_class.marker?(['x'])).to be(false)
  end
end
