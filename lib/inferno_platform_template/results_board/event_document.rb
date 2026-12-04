# The interop document: the ONE place FHIR content leaves a session (hl7au/au-fhir-inferno#248).
#
# A document is copied only when a registered team, inside an event with interop on, sends
# shareDocument: true and syntheticDataOnly: true with a submission. The bytes come from
# exactly one place per path, which EventEvidence reads:
#   generated and retrieved  the response_body of the request the AU PS acquisition test
#                            recorded for that result (never any other request: recorded
#                            bodies elsewhere in a session can hold token responses)
#   pasted                   the bundle_resource input recorded in the acquisition
#                            result's input_json, never any other input
# and nothing else on the request row (URL, headers, request body) is read at all.
#
# Before anything is stored the body is parsed, must be a Bundle of type document whose
# first entry is a Composition, is passed through the #248 session redactor when this image
# carries it, is scrubbed of where it came from (below), is capped in size, and is stored
# re-serialised from the parsed value, never as the raw bytes.
#
# WHERE IT CAME FROM. A document names the server that produced it, and a server URL can
# carry a secret (a token in a query). The copy therefore drops Bundle.link,
# Bundle.signature and every meta.source, and replaces each absolute http(s) fullUrl with a
# urn:uuid (one random UUID per distinct fullUrl, so equal fullUrls stay equal), rewriting
# every reference that pointed at it, absolute or relative, so the document still resolves
# inside itself. Then, if any string anywhere still names the tested server (its origin is
# derived in memory from the acquisition request's URL and never stored), or looks like a
# credential (access_token=, a Bearer token, client_secret), the share is refused with the
# reason and nothing is stored. The attempt is scored either way.
require 'json'
require 'securerandom'
require 'uri'

module InfernoPlatformTemplate
  module ResultsBoard
    module EventDocument
      class Refused < StandardError; end

      # Largest document the exchange stores, in bytes of its re-serialised JSON.
      MAX_SHARE_BYTES = 2 * 1024 * 1024
      # Largest body read in-process to score sections. Bigger than the share cap so a large
      # document still scores; it just cannot be shared.
      MAX_SCORE_BYTES = 8 * 1024 * 1024

      ABSOLUTE = %r{\Ahttps?://}i
      # The "Type/id" at the end of a fullUrl.
      TYPE_AND_ID = %r{([A-Za-z]{1,64}/[A-Za-z0-9.-]{1,64})\z}
      # Shapes that mean a credential travelled with the document.
      CREDENTIALS = [/access_token=/i, %r{\bBearer\s+[A-Za-z0-9._~+/-]{20,}=*}i, /client_secret/i].freeze
      SERVER_NAMED = 'The document still names the tested server after its fullUrl values were rewritten (for ' \
                     'example in a reference, an attachment, an identifier or the narrative), so it was not shared. ' \
                     'Remove the server address from the document to share it.'.freeze
      CREDENTIAL_FOUND = 'The document contains something shaped like a credential (an access_token parameter, a ' \
                         'Bearer token or a client_secret), so it was not shared.'.freeze

      module_function

      # The parsed Bundle for scoring, or nil when the body is missing, too large or not
      # JSON. Never raises: scoring a missing document gives no section points.
      def parse_for_scoring(raw)
        return nil unless raw.is_a?(String) && !raw.empty? && raw.bytesize <= MAX_SCORE_BYTES

        value = JSON.parse(raw)
        value.is_a?(Hash) ? value : nil
      rescue JSON::ParserError
        nil
      end

      # The JSON to store for a shared document. Raises Refused with a reason fit to show.
      # origin: the tested server's origin (scheme://host[:port]), or nil for a pasted Bundle.
      # apply_redactor: false only for the demo seed, whose documents come from the IG package and
      # not from a session.
      def prepare_for_share(document, session_id, origin: nil, apply_redactor: true)
        raise Refused, 'No document was found for the scored path.' unless document.is_a?(Hash)
        raise Refused, 'Only a FHIR Bundle can be shared.' unless document['resourceType'] == 'Bundle'
        raise Refused, 'Only a Bundle of type document can be shared.' unless document['type'] == 'document'
        unless EventScoring.composition(document)
          raise Refused, 'A document Bundle must start with its Composition to be shared.'
        end

        redacted = apply_redactor ? redact(document, session_id) : document
        unless redacted.is_a?(Hash) && redacted['resourceType'] == 'Bundle' && redacted['type'] == 'document'
          raise Refused, 'The document could not be prepared for sharing.'
        end

        clean = scrub(redacted)
        refuse_leaks!(clean, origin)
        json = JSON.generate(clean)
        raise Refused, "The document is larger than #{MAX_SHARE_BYTES / 1024 / 1024} MB and cannot be shared." if json.bytesize > MAX_SHARE_BYTES

        json
      end

      # A copy of the Bundle without Bundle.link, Bundle.signature or any meta.source, and
      # with absolute fullUrls replaced by urn:uuid values and references rewritten to match.
      def scrub(document)
        copy = JSON.parse(JSON.generate(document))
        copy.delete('link')
        copy.delete('signature')
        drop_meta_source!(copy)
        rewrite_full_urls!(copy)
        copy
      end

      def drop_meta_source!(value)
        case value
        when Hash
          meta = value['meta']
          if meta.is_a?(Hash)
            meta.delete('source')
            meta.delete('_source')
            value.delete('meta') if meta.empty?
          end
          value.each_value { |item| drop_meta_source!(item) }
        when Array then value.each { |item| drop_meta_source!(item) }
        end
      end

      def rewrite_full_urls!(bundle)
        absolute = {}
        relative = {}
        Array(bundle['entry']).each do |entry|
          url = entry.is_a?(Hash) ? entry['fullUrl'] : nil
          next unless url.is_a?(String) && url.match?(ABSOLUTE)

          urn = (absolute[url] ||= "urn:uuid:#{SecureRandom.uuid}")
          entry['fullUrl'] = urn
          tail = url[TYPE_AND_ID, 1]
          relative[tail] ||= urn if tail
        end
        rewrite_references!(bundle, absolute, relative) unless absolute.empty?
      end

      def rewrite_references!(value, absolute, relative)
        case value
        when Hash
          value.each do |key, item|
            if key == 'reference' && item.is_a?(String)
              value[key] = resolve(item, absolute, relative)
            else
              rewrite_references!(item, absolute, relative)
            end
          end
        when Array then value.each { |item| rewrite_references!(item, absolute, relative) }
        end
      end

      # The urn for a reference that pointed at a rewritten entry, by its absolute URL or its
      # relative Type/id form, exactly as EventScoring resolves references; anything else is
      # left as it is (a versioned or outside reference that names the server then refuses
      # the share).
      def resolve(reference, absolute, relative)
        text = reference.strip
        return absolute[text] if absolute.key?(text)
        return relative[text] if relative.key?(text)

        reference
      end

      def refuse_leaks!(document, origin)
        host = origin_host(origin)
        each_string(document) do |text|
          raise Refused, CREDENTIAL_FOUND if CREDENTIALS.any? { |pattern| pattern.match?(text) }
          raise Refused, SERVER_NAMED if host && names_host?(text.downcase, host)
        end
      end

      # A hostname with a dot (or an IP address) is matched anywhere; a bare single-label
      # name (a container name such as "hapi") only after "//", so ordinary words do not match.
      def names_host?(text, host)
        return true if text.include?("//#{host}")

        (host.include?('.') || host.include?(':')) && text.include?(host)
      end

      def origin_host(origin)
        return nil if origin.nil?

        host = URI.parse(origin.to_s).host.to_s.downcase.delete_prefix('[').delete_suffix(']')
        host.empty? ? nil : host
      rescue URI::InvalidURIError
        nil
      end

      # Every string value and every key, at any depth.
      def each_string(value, &block)
        case value
        when String then yield value
        when Hash
          value.each do |key, item|
            yield key.to_s
            each_string(item, &block)
          end
        when Array then value.each { |item| each_string(item, &block) }
        end
      end

      # scheme://host[:port] of a URL, for the leak check. Kept in memory only.
      def origin_of(url)
        uri = URI.parse(url.to_s)
        return nil unless uri.is_a?(URI::HTTP) && uri.host

        default = uri.port == uri.default_port
        "#{uri.scheme}://#{uri.host}#{default ? '' : ":#{uri.port}"}"
      rescue URI::InvalidURIError
        nil
      end

      # The #248 redactor, when this image has it. Guarded the way SessionOwnership guards
      # SessionAccess, so a build without the contract still runs (and shares the document
      # unredacted, which is no weaker than Inferno serving the same body today).
      def redact(document, session_id)
        return document unless redactor_available?

        InfernoPlatformTemplate::SessionRedaction.for_session(session_id).redact(document)
      end

      def redactor_available?
        InfernoPlatformTemplate.const_defined?(:SessionRedaction)
      end
    end
  end
end
