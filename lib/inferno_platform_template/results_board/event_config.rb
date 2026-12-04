# A connectathon event is one YAML file, config/board_events/<event-id>.yml, written by the
# organiser. Every file is loaded and validated when the board boots (config.ru and every
# board rake task), and a typo fails the boot naming the file and the key, so a broken
# event never half-runs.
#
#   id: au-ps-demo-2026                 must equal the file name
#   name: AU PS practice track (demo)
#   description: ...                    optional, plain text
#   link: https://...                   optional, https only
#   starts_at: 2026-12-01T09:00:00+10:00
#   ends_at: 2027-02-26T17:00:00+11:00
#   practice_ends: ...                  optional; at or before starts_at
#   suites: [au_ps_v100, au_ps_v110_draft]
#   registration:
#     code_required: true
#     code_env: RESULTS_BOARD_EVENT_CODE_AU_PS_DEMO   the code itself lives in this env var
#   scoring:                            optional; each key overrides one default
#     generated: 60
#     retrieved: 40
#     pasted: 10
#     per_section: 10
#     sections_cap: 100
#     must_support_max: 60
#   interop: true
#   archived: false                     true makes the live event read-only
#   archive_note: ...                   optional, shown on the archive
#   screenshot_storage_mb: 200          optional; total report screenshot bytes the event
#                                       stores, after which screenshots are refused
#
# The registration code is never in the file: a file is committed, and a code in it would
# be public. With code_required true and the variable unset, registration is closed
# (fail closed), not open.
require 'time'
require 'uri'
require 'yaml'

module InfernoPlatformTemplate
  module ResultsBoard
    module EventConfig
      class Invalid < StandardError; end

      DIR = File.expand_path('../../../config/board_events', __dir__)
      DAY = 86_400

      KEYS = %w[id name description link starts_at ends_at practice_ends suites registration scoring interop
                archived archive_note screenshot_storage_mb].freeze
      REQUIRED = %w[id name starts_at ends_at suites registration].freeze
      REGISTRATION_KEYS = %w[code_required code_env].freeze
      SCORING_DEFAULTS = {
        'generated' => 60, 'retrieved' => 40, 'pasted' => 10,
        'per_section' => 10, 'sections_cap' => 100, 'must_support_max' => 60
      }.freeze
      DEFAULT_SCREENSHOT_STORAGE_MB = 200
      EVENT_ID = /\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/
      ENV_NAME = /\A[A-Z][A-Z0-9_]{2,100}\z/
      # The event track is the AU PS track: scoring reads the AU PS kit's groups.
      SUITE_ID = /\Aau_ps_[a-z0-9_]{1,80}\z/
      STATES = %w[upcoming practice live ended archived].freeze

      Event = Struct.new(:id, :name, :description, :link, :starts_at, :ends_at, :practice_ends, :suites,
                         :code_required, :code_env, :points, :interop, :archived, :archive_note,
                         :screenshot_storage_mb, keyword_init: true) do
        def screenshot_storage_bytes
          screenshot_storage_mb * 1024 * 1024
        end

        # archived, ended, live, practice or upcoming, in that order of precedence.
        def state(now = Time.now)
          return 'archived' if archived
          return 'ended' if now >= ends_at
          return 'live' if now >= starts_at
          return 'practice' if practice?(now)

          'upcoming'
        end

        def practice?(now = Time.now)
          !practice_ends.nil? && now < practice_ends && !archived
        end

        # Submissions and exchange reports: during practice and while live.
        def open_for_attempts?(now = Time.now)
          %w[practice live].include?(state(now))
        end

        # Registration also opens before practice or the event begins.
        def open_for_registration?(now = Time.now)
          %w[upcoming practice live].include?(state(now))
        end

        # Attempts made before practice ended belong to practice; the live board never
        # counts them.
        def practice_time?(time)
          !practice_ends.nil? && time < practice_ends
        end

        def registration_code
          return nil unless code_required

          value = ENV[code_env].to_s
          value.empty? ? nil : value
        end

        # The most recent daily reset boundary at or before now: the time of day that
        # practice_ends names, on an earlier day. nil once practice is over.
        def reset_boundary(now = Time.now)
          return nil unless practice?(now)

          days = ((practice_ends - now) / DAY).ceil
          days = 1 if days < 1
          practice_ends - (days * DAY)
        end
      end

      module_function

      def events(dir = DIR)
        @events ||= {}
        @events[dir] ||= load!(dir)
      end

      def find(id, dir = DIR)
        events(dir)[id.to_s]
      end

      def reload!
        @events = {}
      end

      # Every event file in dir, validated. Raises Invalid naming the file and key.
      def load!(dir = DIR)
        Dir[File.join(dir, '*.yml')].sort.each_with_object({}) do |path, all|
          event = parse_file(path)
          raise Invalid, "#{File.basename(path)}: duplicate event id #{event.id}" if all.key?(event.id)

          all[event.id] = event
        end
      end

      def parse_file(path)
        name = File.basename(path)
        data = YAML.safe_load(File.read(path), permitted_classes: [Time, Date], aliases: false)
        event = parse(data, name)
        raise Invalid, "#{name}: id #{event.id} must match the file name" unless name == "#{event.id}.yml"

        event
      rescue Psych::Exception => e
        raise Invalid, "#{name}: not valid YAML (#{e.class})"
      end

      def parse(data, name = 'event')
        raise Invalid, "#{name}: expected a mapping of event settings" unless data.is_a?(Hash)

        unknown = data.keys.map(&:to_s) - KEYS
        raise Invalid, "#{name}: unknown key #{unknown.first}" if unknown.any?

        REQUIRED.each { |key| raise Invalid, "#{name}: missing key #{key}" unless data.key?(key) }

        id = data['id']
        raise Invalid, "#{name}: id must be lower-case letters, digits and hyphens" unless id.is_a?(String) && id.match?(EVENT_ID)

        starts_at = time(data['starts_at'], 'starts_at', name)
        ends_at = time(data['ends_at'], 'ends_at', name)
        practice_ends = data['practice_ends'].nil? ? nil : time(data['practice_ends'], 'practice_ends', name)
        raise Invalid, "#{name}: ends_at must be after starts_at" unless ends_at > starts_at
        if practice_ends && practice_ends > starts_at
          raise Invalid, "#{name}: practice_ends must be at or before starts_at, so resets stop before the event"
        end

        registration = registration(data['registration'], name)
        Event.new(
          id: id,
          name: text(data['name'], 'name', name, 120, required: true),
          description: text(data['description'], 'description', name, 1000),
          link: link(data['link'], name),
          starts_at: starts_at, ends_at: ends_at, practice_ends: practice_ends,
          suites: suites(data['suites'], name),
          code_required: registration[:code_required], code_env: registration[:code_env],
          points: points(data['scoring'], name),
          interop: boolean(data.fetch('interop', true), 'interop', name),
          archived: boolean(data.fetch('archived', false), 'archived', name),
          archive_note: text(data['archive_note'], 'archive_note', name, 1000),
          screenshot_storage_mb: storage(data.fetch('screenshot_storage_mb', DEFAULT_SCREENSHOT_STORAGE_MB), name)
        ).freeze
      end

      def time(value, key, name)
        case value
        when Time then value
        when String
          raise Invalid, "#{name}: #{key} needs a time zone offset" unless value.match?(/(?:Z|[+-]\d\d:\d\d)\z/)

          Time.iso8601(value)
        else raise Invalid, "#{name}: #{key} must be an ISO 8601 date and time"
        end
      rescue ArgumentError
        raise Invalid, "#{name}: #{key} must be an ISO 8601 date and time"
      end

      def text(value, key, name, max, required: false)
        return nil if value.nil? && !required
        raise Invalid, "#{name}: #{key} must be text" unless value.is_a?(String) && !value.strip.empty?
        raise Invalid, "#{name}: #{key} is longer than #{max} characters" if value.length > max

        value.gsub(/[\x00-\x09\x0b-\x1f\x7f]/, ' ').strip
      end

      def link(value, name)
        return nil if value.nil?

        uri = URI.parse(value.to_s)
        raise Invalid, "#{name}: link must be an https URL" unless uri.is_a?(URI::HTTPS) && uri.host

        value
      rescue URI::InvalidURIError
        raise Invalid, "#{name}: link must be an https URL"
      end

      def suites(value, name)
        unless value.is_a?(Array) && !value.empty? && value.all? { |suite| suite.is_a?(String) && suite.match?(SUITE_ID) }
          raise Invalid, "#{name}: suites must list AU PS suite ids, for example au_ps_v100"
        end
        raise Invalid, "#{name}: suites cannot include a CI-build suite" if value.any? { |suite| suite.end_with?('_ci_build') }

        value.uniq.freeze
      end

      def registration(value, name)
        raise Invalid, "#{name}: registration must be a mapping" unless value.is_a?(Hash)

        unknown = value.keys.map(&:to_s) - REGISTRATION_KEYS
        raise Invalid, "#{name}: unknown key registration.#{unknown.first}" if unknown.any?

        required = boolean(value.fetch('code_required', false), 'registration.code_required', name)
        env = value['code_env']
        if required && !(env.is_a?(String) && env.match?(ENV_NAME))
          raise Invalid, "#{name}: registration.code_env must name an environment variable when a code is required"
        end
        if !env.nil? && !(env.is_a?(String) && env.match?(ENV_NAME))
          raise Invalid, "#{name}: registration.code_env must be an environment variable name"
        end

        { code_required: required, code_env: env }
      end

      def points(value, name)
        return SCORING_DEFAULTS.dup.freeze if value.nil?
        raise Invalid, "#{name}: scoring must be a mapping" unless value.is_a?(Hash)

        unknown = value.keys.map(&:to_s) - SCORING_DEFAULTS.keys
        raise Invalid, "#{name}: unknown key scoring.#{unknown.first}" if unknown.any?

        value.each do |key, points|
          raise Invalid, "#{name}: scoring.#{key} must be a whole number from 0 to 1000" unless points.is_a?(Integer) && points.between?(0, 1000)
        end
        SCORING_DEFAULTS.merge(value.transform_keys(&:to_s)).freeze
      end

      def storage(value, name)
        raise Invalid, "#{name}: screenshot_storage_mb must be a whole number from 1 to 100000" unless value.is_a?(Integer) && value.between?(1, 100_000)

        value
      end

      def boolean(value, key, name)
        raise Invalid, "#{name}: #{key} must be true or false" unless [true, false].include?(value)

        value
      end
    end
  end
end
