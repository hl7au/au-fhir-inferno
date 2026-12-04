# What a publisher declares about themselves, and the consent they give, validated the
# way the feedback intake validates reporter text: plain text, length caps, control and
# Unicode format characters stripped, and no URL, session link or session ID anywhere.
#
# Names are rendered with textContent on the pages and XML-escaped in the badge, so this is
# not the line of defence against markup. It keeps the board readable and keeps it from
# carrying links, session references or claims the board must never make.
require_relative '../feedback_intake'

module InfernoPlatformTemplate
  module ResultsBoard
    module Declaration
      class Invalid < StandardError; end

      CONSENTS = {
        'publicDisplay' => 'Confirm that this summary and your organisation and product names will be public.',
        'notCertification' => 'Confirm that you understand a board entry is not certification or endorsement.',
        'testDataOnly' => 'Confirm that the tested system held only synthetic or test data.'
      }.freeze

      VERIFICATION_LEVELS = %w[self_declared endpoint_verified organisation_verified].freeze

      # Letters (with combining marks), digits, spaces and a little punctuation that real
      # organisation and product names use. No slash, so no path; no @, #, <, >, [ or ].
      NAME_UNSAFE = /[^\p{L}\p{M}\p{N} .,:()'&+_-]/
      PRODUCT_VERSION = /\A[A-Za-z0-9][A-Za-z0-9 ._+()-]{0,39}\z/
      URL_LIKE = %r{://|\bwww\.|\A[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:au|com|org|net|io|health|app|dev|info)\z}i
      # The board never says these, so a declared name cannot make it say them.
      CLAIMS = /\b(?:certifi\w*|conforman\w*|conformity|complian\w*|approv\w*|accredit\w*|endorse\w*)/i
      SLUG = /\A[a-z0-9](?:[a-z0-9-]{0,78}[a-z0-9])?\z/
      TOKEN = /\A[A-Za-z0-9_-]{43}\z/
      SESSION_ID = /\A[A-Za-z0-9_-]{1,100}\z/

      module_function

      def session_id(value)
        raise Invalid, 'Open this page from a test session to publish its result.' unless value.is_a?(String) && value.match?(SESSION_ID)

        value
      end

      def consent!(value)
        consent = value.is_a?(Hash) ? value : {}
        CONSENTS.each { |key, message| raise Invalid, message unless consent[key] == true }
        true
      end

      # { organisation:, product:, product_version: } from the publisher object.
      def publisher(value, session_id:)
        raise Invalid, 'Enter your organisation and product names.' unless value.is_a?(Hash)

        declared = {
          organisation: name(value['organisation'], 'organisation name', session_id),
          product: name(value['product'], 'product name', session_id),
          product_version: product_version(value['productVersion'], session_id)
        }
        raise Invalid, 'Enter your organisation name.' if declared[:organisation].length < 2
        raise Invalid, 'Enter your product name.' if declared[:product].empty?

        declared
      end

      def product_version(value, session_id)
        return nil if value.nil? || value == ''
        raise Invalid, 'The product version is too long.' unless value.is_a?(String) && value.length <= 40

        text = plain(value)
        return nil if text.empty?
        raise Invalid, 'Use only letters, digits, spaces and . _ + ( ) - in the product version.' unless text.match?(PRODUCT_VERSION)

        refuse_references!(text, session_id, 'product version')
        text
      end

      def name(value, label, session_id)
        raise Invalid, "Enter your #{label}." unless value.is_a?(String)
        raise Invalid, "The #{label} is too long." if value.length > 100

        text = plain(value)
        raise Invalid, "Use only letters, digits, spaces and . , : ( ) ' & + _ - in the #{label}." if text.match?(NAME_UNSAFE)
        raise Invalid, "Remove the web address from the #{label}." if text.match?(URL_LIKE)
        raise Invalid, "Describe the #{label} without certification or compliance claims." if text.match?(CLAIMS)

        refuse_references!(text, session_id, label)
        text
      end

      def refuse_references!(text, session_id, label)
        raise Invalid, "Remove the session link from the #{label}." if text.match?(FeedbackIntake::SESSION_URL)
        raise Invalid, "Remove the session ID from the #{label}." if session_id && text.include?(session_id)
      end

      # Control characters become spaces and Unicode format characters (\p{Cf}: bidi
      # overrides, zero-width joiners) are removed, as in the feedback intake.
      def plain(value)
        value.gsub(/[\x00-\x1f\x7f]/, ' ').gsub(/\p{Cf}/, '').squeeze(' ').strip
      end

      # An exchange report note: optional plain text, capped, with no web address, session
      # link or markup characters that would read as a link. Rendered with textContent.
      def note(value, max)
        return nil if value.nil? || value == ''
        raise Invalid, 'The note must be text.' unless value.is_a?(String)
        raise Invalid, "The note is longer than #{max} characters." if value.length > max

        text = value.gsub(/[\x00-\x09\x0b-\x1f\x7f]/, ' ').gsub(/\p{Cf}/, '').gsub(/[ \t]+/, ' ').strip
        raise Invalid, 'Remove the web address from the note.' if text.match?(%r{://|\bwww\.}i)
        raise Invalid, 'Remove the session link from the note.' if text.match?(FeedbackIntake::SESSION_URL)

        text.empty? ? nil : text
      end

      def slug(value)
        raise Invalid, 'The publisher reference is invalid.' unless value.is_a?(String) && value.match?(SLUG)

        value
      end

      def token(value)
        raise Invalid, 'Enter the management token you saved when you first published.' unless value.is_a?(String) && value.match?(TOKEN)

        value
      end
    end
  end
end
