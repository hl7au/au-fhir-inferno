# A small same-origin intake for public community feedback. The GitHub credential
# stays in the web process; the browser never receives it or the raw issue API.
require 'json'
require 'digest'
require 'ipaddr'
require 'net/http'
require 'redis-client'
require 'time'
require_relative 'feedback_reference'

module InfernoPlatformTemplate
  class FeedbackIntake
    PATH = '/feedback/api/reports'.freeze
    PREVIEW_PATH = '/feedback/api/preview'.freeze
    CONFIG_PATH = '/feedback/api/config'.freeze
    MAX_BODY_BYTES = 4096
    REFERENCE = /\A[A-Za-z0-9_-]{1,160}\z/
    # Release-shaped only (1.5.0, 1.1.0-draft): digits first, at least one dot.
    VERSION = /\A\d+(?:\.\d+){1,3}(?:[-+][A-Za-z0-9.-]{1,40})?\z/
    OUTCOMES = %w[pass fail error skip omit cancel wait other].freeze
    # A session link with or without a scheme or host: an Inferno UI path, an API path,
    # or this form's own ?session= link.
    # The session segment must look like an Inferno ID: 6 to 12 Base62 characters with
    # at least one digit or capital (all but about 0.007% of real IDs), so lowercase
    # prose such as "suites/groups/tests" still passes. Case-sensitive on purpose.
    SESSION_ID_SEGMENT = '(?=[A-Za-z0-9]*[A-Z0-9])[A-Za-z0-9]{6,12}\\b'.freeze
    SESSION_URL = %r{\bsuites/[A-Za-z0-9_-]+/#{SESSION_ID_SEGMENT}|\btest_sessions/#{SESSION_ID_SEGMENT}|[?&]session=[A-Za-z0-9_-]+}
    # A word-character local part (so no "!@octocat" mention) and a dotted domain.
    EMAIL = /\A\w[\w.%+'-]{0,63}@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+\z/
    TEST_NAME_UNSAFE = %r{[^\p{L}\p{N} .,:()'/_-]}
    # Credential shapes a reporter may paste from a request log, a test message or a
    # config file. A secret posted to a public issue cannot be fully withdrawn (watchers
    # are emailed the body, and GitHub keeps its edit history), so it is refused before
    # it leaves. This catches the common shapes, not every secret: a digitless or
    # unlabelled value still passes, and the reporter's own review remains the defence.
    JWT = /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/
    BEARER = %r{\bBearer\s+(?=[A-Za-z0-9._~+/-]*\d)[A-Za-z0-9._~+/-]{16,}}i
    # Checked by decoding (see credential?), because Basic is also a FHIR resource type.
    BASIC = %r{\bBasic\s+([A-Za-z0-9+/]{8,}={0,2})(?![A-Za-z0-9+/=])}i
    # A secret-named key in snake, kebab or camel case, with any prefix (so
    # INFERNO_CLIENT_SECRET too), then a value of 6 or more characters that contains a
    # digit. The value may hold any punctuation a password or a percent-encoded form
    # body can (P@ssw0rd, p%40ss1), but stops at whitespace, quotes, separators, ":",
    # "?" and brackets, so a URL, a time or "[redacted]" is not taken for a secret, and a
    # value starting with a date is skipped. Prose such as "the access token expired"
    # has no ":" or "=" and passes. A bare "token" key is left out: FHIR has a token
    # search parameter type, so "code token: 85354-9" is ordinary report text.
    SECRET_PAIR = %r{
      (?<![A-Za-z])
      (?:client[_-]?secret|(?:access|refresh|id|auth|session|bearer|api)[_-]?token|api[_-]?key|secret[_-]?key|passw(?:or)?d|secret)
      ["']?\s*[:=]\s*["']?
      (?!\d{4}-\d\d-\d\d(?:$|[^0-9A-Za-z]|T\d))(?=[^\s"'&,;:?{}\[\]()<>]*\d)[^\s"'&,;:?{}\[\]()<>]{6,}
    }xi
    URL_USERINFO = %r{://[^/\s:@]*:[^/\s@]+@}
    PRIVATE_KEY = /-----BEGIN [A-Z ]*PRIVATE KEY-----/
    CREDENTIAL = Regexp.union(JWT, BEARER, SECRET_PAIR, URL_USERINFO, PRIVATE_KEY)

    def initialize(app, token: ENV['FEEDBACK_GITHUB_TOKEN'], issue_client: nil, limiter: nil)
      @app = app
      @issue_client = issue_client || GitHubIssueClient.new(token) unless token.to_s.empty?
      @limiter = limiter || RedisLimiter.new
    end

    def call(env)
      request = Rack::Request.new(env)
      return json(200, enabled: submissions_enabled?) if request.get? && request.path == CONFIG_PATH
      return @app.call(env) unless [PATH, PREVIEW_PATH].include?(request.path)

      handle(request)
    end

    class InvalidReport < StandardError; end

    TOO_MANY = 'Too many reports just now. Please try again later or use GitHub directly.'.freeze
    CREDENTIAL_FOUND = 'Remove the token, secret or password before submitting.'.freeze
    PAUSED = 'Account-free feedback is paused just now. You can still post this report through GitHub.'.freeze

    private

    # Only the intake's own requests reach these rescues; everything else passes
    # through call to the next app untouched. Every outcome logs one line (see log).
    def handle(request)
      return refuse(request, 405, 'method', 'Method not allowed') unless request.post?
      if request.path == PATH && !@issue_client
        return refuse(request, 503, 'not configured', 'Anonymous submission is not configured here yet.')
      end
      unless same_origin?(request)
        return refuse(request, 403, 'cross-origin', 'Open this form on the Inferno site to submit feedback.')
      end
      return refuse(request, 415, 'not JSON', 'Expected JSON') unless request.media_type == 'application/json'

      raw = String.new(request.body&.read(MAX_BODY_BYTES + 1).to_s, encoding: Encoding::UTF_8)
      return refuse(request, 413, 'too long', 'Feedback is too long.') if raw.bytesize > MAX_BODY_BYTES
      return refuse(request, 422, 'invalid UTF-8', 'The report could not be read.') unless raw.valid_encoding?

      data = JSON.parse(raw)
      report = build_report(data)
      # Rendering derives the slow feedback reference, so it runs only after a limit
      # admits the request.
      if request.path == PREVIEW_PATH
        return refuse(request, 429, 'preview limit', TOO_MANY) unless @limiter.preview_allowed?(request.ip)

        preview = render(report).slice(:title, :context, :expected, :actual, :reporter, :body)
        log('preview shown')
        return json(200, preview)
      end

      case @limiter.admit(request.ip)
      when :disabled then return refuse(request, 503, 'paused', PAUSED)
      when :source_limited then return refuse(request, 429, 'source_limited', TOO_MANY)
      when :global_limited then return refuse(request, 429, 'global_limited', TOO_MANY)
      end

      issue = render(report)
      url = @issue_client.create(title: issue[:title], body: issue[:body])
      # The private link from the public issue back to the session. Tempo keeps the
      # feedback reference for 48 hours; this line keeps the session ID for as long as
      # the logs are retained.
      log('report posted', url) do
        ["ref=#{FeedbackReference.for(report[:session_id]) || 'none'}", "session=#{report[:session_id] || 'none'}",
         "kind=#{report[:kind]}", "suite=#{report[:suite_id] || 'none'}"]
      end
      json(201, url: url)
    rescue JSON::ParserError
      refuse(request, 422, 'unreadable JSON', 'The report could not be read.')
    rescue InvalidReport => e
      # InvalidReport messages are fixed strings, never reporter text.
      refuse(request, 422, e.message, e.message)
    rescue RedisClient::Error
      refuse(request, 503, 'Redis unavailable', 'Feedback intake is temporarily unavailable. Please try again later.')
    rescue GitHubIssueClient::Failure
      # The client has already logged the GitHub status or error class.
      refuse(request, 502, 'GitHub', 'The issue could not be posted. Please try again later or use GitHub directly.')
    rescue StandardError => e
      # Fail closed on anything unexpected. Log the class only: exception messages
      # (JSON errors in particular) can quote the report body.
      refuse(request, 500, e.class.to_s,
             'The report could not be processed. Please try again later or use GitHub directly.')
    end

    def refuse(request, status, reason, error)
      log("#{request.path == PREVIEW_PATH ? 'preview' : 'report'} refused", "HTTP #{status} (#{reason})")
      json(status, error: error)
    end

    # Off without a token, and while a maintainer has set the moderation switch
    # (feedback:disabled in Redis). If Redis cannot answer, the button stays hidden.
    def submissions_enabled?
      !@issue_client.nil? && !@limiter.disabled?
    rescue RedisClient::Error
      false
    end

    # One line per intake outcome, so usage, refusals and pauses are visible in the
    # logs. The intake sits above Inferno's request logger, which never sees it. Only
    # fixed words and validated identifiers are logged, never the report body.
    # A log failure must never turn a posted report into an error for the reporter, so
    # details that need computing come from a block evaluated inside the rescue.
    def log(event, *details)
      details += yield if block_given?
      $stderr.puts ['Feedback intake:', event, *details].join(' ')
    rescue StandardError
      nil
    end

    def same_origin?(request)
      origin = request.get_header('HTTP_ORIGIN')
      origin && origin == request.base_url
    end

    def build_report(data)
      raise InvalidReport, 'The report is incomplete.' unless data.is_a?(Hash)
      raise InvalidReport, 'The report is incomplete.' unless data['website'].to_s.empty?

      kind = data['type']
      raise InvalidReport, 'Choose a feedback type.' unless %w[result general].include?(kind)

      expected = prose(data['expected'])
      actual = prose(data['actual'])
      raise InvalidReport, 'Describe what you expected and what happened.' if expected.empty? || actual.empty?

      session_id = reference(data['sessionId'], optional: true)
      suite_id = reference(data['suiteId'], optional: kind == 'general')
      test_id = reference(data['testId'], optional: kind == 'general')
      outcome = data['outcome'].to_s
      if kind == 'result' && !OUTCOMES.include?(outcome)
        raise InvalidReport, 'Choose a result outcome.'
      end

      identity = data['identity']
      raise InvalidReport, 'Choose how your report will be attributed.' unless %w[anonymous named].include?(identity)
      name = plain(data['name'], 100)
      email = plain(data['email'], 254)
      if identity == 'named'
        raise InvalidReport, 'Enter a name or contact email.' if name.empty? && email.empty?
        raise InvalidReport, 'Confirm that your contact details will be public.' unless data['publishContact'] == true
        raise InvalidReport, 'Enter a valid contact email.' if !email.empty? && !email.match?(EMAIL)
      else
        name = ''
        email = ''
      end
      test_name = kind == 'result' ? test_name(data['testName']) : ''

      # Inferno test IDs are always prefixed by their suite ID, so a pasted session ID
      # or anything else typed into the test ID box is refused.
      if kind == 'result' && !test_id.start_with?("#{suite_id}-")
        raise InvalidReport, 'The test ID does not belong to the chosen suite.'
      end
      kit_version = version(data['kitVersion'])
      suite_version = version(data['suiteVersion'])

      # Every field that reaches the public issue, as it will be published.
      [expected, actual, name, email, test_name, suite_id, test_id, kit_version, suite_version].compact.each do |text|
        raise InvalidReport, 'Remove the session URL before submitting.' if text.match?(SESSION_URL)
        raise InvalidReport, 'Remove the session ID before submitting.' if session_id && text.include?(session_id)
        raise InvalidReport, CREDENTIAL_FOUND if credential?(text)
      end

      {
        kind: kind, session_id: session_id, suite_id: suite_id, test_id: test_id, outcome: outcome,
        test_name: test_name, expected: expected, actual: actual,
        kit_version: kit_version, suite_version: suite_version,
        result_time: timestamp(data['resultTime']),
        reporter: identity == 'anonymous' ? 'Anonymous community member' :
          [name, (email.empty? ? '' : "Contact email (public): #{email}")].reject(&:empty?).join("\n")
      }
    end

    # Turns a validated report into the public issue. Every piece of reporter text is
    # inside a fenced text block, where GitHub renders no markdown, HTML, links,
    # mentions or issue references, and creates no cross-reference backlinks.
    def render(report)
      result = report[:kind] == 'result'
      suite_id = report[:suite_id]
      kit = suite_id.to_s.start_with?('au_core_') ? 'AU Core Test Kit' :
        (suite_id.to_s.start_with?('au_ps_') ? 'AU PS Test Kit' : 'Not specified')
      test_name = report[:test_name]
      title = result ? "AU Inferno result feedback: #{(test_name.empty? ? report[:test_id] : test_name)[0, 120]}" :
        'AU Inferno general feedback'
      context = [
        "Test kit: #{kit}",
        "Test kit version: #{report[:kit_version] || 'Not available'}",
        "Suite ID: #{suite_id || 'Not specified'}",
        "Suite version: #{report[:suite_version] || 'Not available'}",
        "Test: #{result ? (test_name.empty? ? 'Not available' : test_name) : 'Not applicable'}",
        "Test ID: #{result ? report[:test_id] : 'Not applicable'}",
        "Outcome: #{result ? report[:outcome] : 'Not applicable'}",
        "Result time (UTC): #{result ? (report[:result_time] || 'Not available') : 'Not applicable'}",
        "Feedback time (UTC): #{Time.now.utc.iso8601}",
        "Feedback reference: #{FeedbackReference.for(report[:session_id]) || 'Not available'}"
      ].join("\n")
      body = [
        '> Submitted through the AU Inferno feedback form. Reporter text has not been independently verified.',
        "**Feedback type:** #{result ? 'Problem with a test result' : 'General feedback'}",
        "## Reporter\n\n#{fenced(report[:reporter])}",
        "## Test context\n\n#{fenced(context)}",
        "## What I expected\n\n#{fenced(report[:expected])}",
        "## What happened\n\n#{fenced(report[:actual])}"
      ].join("\n\n")
      report.slice(:expected, :actual, :reporter).merge(title: title, context: context, body: body)
    end

    # Callers strip backticks and tildes from the text first, so no line inside can
    # close the fence.
    def fenced(text)
      "```text\n#{text}\n```"
    end

    def reference(value, optional: false)
      return nil if optional && value.to_s.empty?
      raise InvalidReport, 'A suite, test or session reference is invalid.' unless value.is_a?(String) && value.match?(REFERENCE)

      value
    end

    def version(value)
      value.is_a?(String) && value.match?(VERSION) ? value : nil
    end

    # Normalised, so the client cannot smuggle whitespace or blank lines into the
    # context block (Time.iso8601 tolerates surrounding whitespace).
    def timestamp(value)
      return nil unless value.is_a?(String) && !value.empty? && value.length <= 50

      Time.iso8601(value).utc.iso8601
    rescue ArgumentError
      nil
    end

    # The test name comes from the client, so the title takes only a conservative
    # character set: never #, @, <, >, [, ], backticks or a URL.
    def test_name(value)
      return '' unless value.is_a?(String)
      raise InvalidReport, 'A report field is too long.' if value.length > 150

      # Checked before the unsafe characters become spaces, which would break up a key=value.
      raise InvalidReport, CREDENTIAL_FOUND if credential?(value)

      name = fence_safe(value).gsub(TEST_NAME_UNSAFE, ' ').squeeze(' ').strip
      name.match?(%r{://|www\.}i) ? '' : name
    end

    def credential?(text)
      return true if text.match?(CREDENTIAL)

      text.scan(BASIC).any? do |(encoded)|
        decoded = encoded.unpack1('m').force_encoding(Encoding::UTF_8)
        decoded.valid_encoding? && decoded.match?(/\A[[:print:]]*:[[:print:]]*\z/)
      end
    end

    def plain(value, max)
      return '' unless value.is_a?(String)
      raise InvalidReport, 'A report field is too long.' if value.length > max

      fence_safe(value.gsub(/[\x00-\x1f\x7f]/, ' ')).strip
    end

    def prose(value)
      return '' unless value.is_a?(String)
      raise InvalidReport, 'A description is too long.' if value.length > 800

      fence_safe(value.gsub(/\r\n?/, "\n").gsub(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, '')).strip
    end

    # Backticks and tildes could close a fence. Format characters (U+202E, U+2066,
    # U+200B and the rest of \p{Cf}) can disguise or reorder what a reader sees.
    def fence_safe(text)
      text.gsub(/[`~\p{Cf}]/, '')
    end

    def json(status, object)
      [status, { 'Content-Type' => 'application/json', 'Cache-Control' => 'no-store',
                 'X-Content-Type-Options' => 'nosniff' }, [JSON.generate(object)]]
    end

    # Redis-backed limits shared by every web pod, and the moderation switch.
    #
    # A report counts against its source (an IPv4 address, or an IPv6 /64, which one
    # subscriber usually controls whole) and then against hourly and daily totals.
    # The totals move only for a report that is admitted, so sources already over
    # their own limit cannot use rejected requests to exhaust them. The daily total
    # also bounds the burst a fixed hourly window allows across an hour boundary.
    # Previews have their own per-source limit and never touch the totals.
    class RedisLimiter
      DISABLED_KEY = 'feedback:disabled'.freeze
      SOURCE_PER_HOUR = 20
      ALL_PER_HOUR = 100
      ALL_PER_DAY = 300
      PREVIEWS_PER_HOUR = 120
      # Across all sources: bounds the CPU spent deriving references (about 13 ms each,
      # holding the GVL) however many addresses a caller controls.
      ALL_PREVIEWS_PER_HOUR = 2000
      RESULTS = { 0 => :ok, 1 => :source_limited, 2 => :global_limited, 3 => :disabled }.freeze

      SUBMIT_SCRIPT = <<~LUA.freeze
        if redis.call('EXISTS', KEYS[1]) == 1 then return 3 end
        local source = redis.call('INCR', KEYS[2])
        if source == 1 then redis.call('EXPIRE', KEYS[2], 7200) end
        if source > tonumber(ARGV[1]) then return 1 end
        local hour = tonumber(redis.call('GET', KEYS[3]) or '0')
        local day = tonumber(redis.call('GET', KEYS[4]) or '0')
        if hour >= tonumber(ARGV[2]) or day >= tonumber(ARGV[3]) then return 2 end
        if redis.call('INCR', KEYS[3]) == 1 then redis.call('EXPIRE', KEYS[3], 7200) end
        if redis.call('INCR', KEYS[4]) == 1 then redis.call('EXPIRE', KEYS[4], 172800) end
        return 0
      LUA

      PREVIEW_SCRIPT = <<~LUA.freeze
        local source = redis.call('INCR', KEYS[1])
        if source == 1 then redis.call('EXPIRE', KEYS[1], 7200) end
        if source > tonumber(ARGV[1]) then return 0 end
        local all = redis.call('INCR', KEYS[2])
        if all == 1 then redis.call('EXPIRE', KEYS[2], 7200) end
        if all > tonumber(ARGV[2]) then return 0 end
        return 1
      LUA

      # The limit key for a client address: IPv4 as is, IPv6 by its /64.
      def self.source(ip)
        address = IPAddr.new(ip.to_s).native
        address.ipv6? ? "#{address.mask(64)}/64" : address.to_s
      rescue IPAddr::Error
        ip.to_s
      end

      def initialize(url: ENV.fetch('REDIS_URL', 'redis://localhost:6379'), pool: nil)
        @pool = pool || RedisClient.config(url: url).new_pool(size: 5, timeout: 0.5)
      end

      # One of :ok, :source_limited, :global_limited or :disabled.
      def admit(ip, now: Time.now)
        hour = now.to_i / 3600
        day = now.to_i / 86_400
        keys = [DISABLED_KEY, "feedback:ip:#{digest(ip)}:#{hour}", "feedback:all:#{hour}", "feedback:day:#{day}"]
        result = @pool.with do |redis|
          redis.call('EVAL', SUBMIT_SCRIPT, keys.size, *keys, SOURCE_PER_HOUR, ALL_PER_HOUR, ALL_PER_DAY)
        end
        RESULTS.fetch(result)
      end

      def preview_allowed?(ip, now: Time.now)
        hour = now.to_i / 3600
        keys = ["feedback:preview:#{digest(ip)}:#{hour}", "feedback:preview-all:#{hour}"]
        @pool.with do |redis|
          redis.call('EVAL', PREVIEW_SCRIPT, keys.size, *keys, PREVIEWS_PER_HOUR, ALL_PREVIEWS_PER_HOUR)
        end == 1
      end

      def disabled?
        @pool.with { |redis| redis.call('EXISTS', DISABLED_KEY) } == 1
      end

      private

      def digest(ip)
        Digest::SHA256.hexdigest(self.class.source(ip))[0, 24]
      end
    end

    class GitHubIssueClient
      class Failure < StandardError; end

      DEFAULT_REPOSITORY = 'hl7au/au-fhir-inferno'.freeze
      REPOSITORY = %r{\A[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}\z}

      attr_reader :repository

      # FEEDBACK_GITHUB_REPOSITORY points the intake at another repository, for a live
      # test against a throwaway repository or a fork. Production leaves it unset.
      def initialize(token, repository: ENV.fetch('FEEDBACK_GITHUB_REPOSITORY', DEFAULT_REPOSITORY))
        raise ArgumentError, 'FEEDBACK_GITHUB_REPOSITORY must be owner/name' unless repository.to_s.match?(REPOSITORY)

        @token = token
        @repository = repository
        @url = URI("https://api.github.com/repos/#{repository}/issues")
        @issue_url = %r{\Ahttps://github\.com/#{Regexp.escape(repository)}/issues/\d+\z}
      end

      def create(title:, body:)
        request = Net::HTTP::Post.new(@url)
        request['Accept'] = 'application/vnd.github+json'
        request['Authorization'] = "Bearer #{@token}"
        request['User-Agent'] = 'au-inferno-feedback'
        request['X-GitHub-Api-Version'] = '2026-03-10'
        request.body = JSON.generate(title: title, body: body)
        response = Net::HTTP.start(@url.host, @url.port, use_ssl: true, open_timeout: 3, read_timeout: 8) do |http|
          http.request(request)
        end
        unless response.code == '201'
          # The status only: an expired or revoked token shows up here as 401 or 403.
          $stderr.puts "Feedback issue post failed: HTTP #{response.code}"
          raise Failure
        end

        url = JSON.parse(response.body)['html_url']
        unless url.is_a?(String) && url.match?(@issue_url)
          # The issue may exist: GitHub answered 201.
          $stderr.puts 'Feedback issue post failed: HTTP 201 without a recognisable issue URL'
          raise Failure
        end

        url
      rescue Failure
        raise
      rescue StandardError => e
        # TLS, protocol, timeout, socket and encoding errors all mean the same thing to
        # the reporter. Log the class only; never the token or request body.
        $stderr.puts "Feedback issue post failed: #{e.class}"
        raise Failure
      end
    end
  end
end
