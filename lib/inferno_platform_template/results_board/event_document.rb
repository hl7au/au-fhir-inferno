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
# first entry is a Composition, is capped in size, is passed through the #248 session
# redactor when this image carries it, and is stored re-serialised from the parsed value,
# never as the raw bytes.
require 'json'

module InfernoPlatformTemplate
  module ResultsBoard
    module EventDocument
      class Refused < StandardError; end

      # Largest document the exchange stores, in bytes of its re-serialised JSON.
      MAX_SHARE_BYTES = 2 * 1024 * 1024
      # Largest body read in-process to score sections. Bigger than the share cap so a large
      # document still scores; it just cannot be shared.
      MAX_SCORE_BYTES = 8 * 1024 * 1024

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
      # apply_redactor: false only for the demo seed, whose documents come from the IG package and
      # not from a session.
      def prepare_for_share(document, session_id, apply_redactor: true)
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

        json = JSON.generate(redacted)
        raise Refused, "The document is larger than #{MAX_SHARE_BYTES / 1024 / 1024} MB and cannot be shared." if json.bytesize > MAX_SHARE_BYTES

        json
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
