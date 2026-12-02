# Posts ONE synthetic report through the real feedback intake (field checks, Redis
# limits, fencing, the GitHub client) to a throwaway repository, and prints the issue
# URL. It never posts to an hl7au repository.
#
#   docker run -d --rm --name fb-redis -p 16379:6379 redis:8.12.0-alpine
#   FEEDBACK_GITHUB_TOKEN=<token> FEEDBACK_GITHUB_REPOSITORY=<you>/<throwaway> \
#     REDIS_URL=redis://localhost:16379/15 bundle exec ruby scripts/feedback-live-test.rb
#
# The token needs Issues: write on that repository only. Delete the issue afterwards.
require 'json'
require 'rack'
require 'rack/mock'
require_relative '../lib/inferno_platform_template/feedback_intake'

repository = ENV.fetch('FEEDBACK_GITHUB_REPOSITORY', '')
abort 'Set FEEDBACK_GITHUB_REPOSITORY to a throwaway owner/name.' if repository.empty?
abort 'Refusing to post a test issue to an hl7au repository.' if repository.downcase.start_with?('hl7au/')
token = ENV.fetch('FEEDBACK_GITHUB_TOKEN', '')
abort 'Set FEEDBACK_GITHUB_TOKEN.' if token.empty?

intake = InfernoPlatformTemplate::FeedbackIntake.new(
  ->(_env) { [404, {}, []] },
  token: token,
  issue_client: InfernoPlatformTemplate::FeedbackIntake::GitHubIssueClient.new(token, repository: repository)
)
report = {
  type: 'result', website: '', sessionId: 'LiveTest0001', suiteId: 'au_core_v200',
  suiteVersion: '2.0.0', kitVersion: '1.5.0',
  testId: 'au_core_v200-au_core_v200_fhir_api-au_core_v030_ballot_capability_statement-au_core_conformance_support',
  testName: '1.1.02 FHIR Server supports the conformance interaction',
  outcome: 'fail', resultTime: Time.now.utc.iso8601,
  expected: "Synthetic live test of the account-free intake. #1 owner/repo#2 <!-- @octocat\n## Not a heading",
  actual: 'If everything after "Synthetic" renders as plain text in a code block, fencing works.',
  identity: 'anonymous', name: '', email: '', publishContact: false
}
env = Rack::MockRequest.env_for(InfernoPlatformTemplate::FeedbackIntake::PATH,
                                method: 'POST', input: JSON.generate(report),
                                'CONTENT_TYPE' => 'application/json',
                                'HTTP_ORIGIN' => 'http://example.org', 'REMOTE_ADDR' => '203.0.113.50')
status, _headers, body = intake.call(env)
puts "HTTP #{status}: #{body.join}"
exit(status == 201 ? 0 : 1)
