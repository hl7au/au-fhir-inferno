# An exchange report as a FHIR R4 DocumentReference: the report is a document about a
# document. Built from Presenter.report, so it carries nothing the JSON does not.
#
#   custodian           the team that shared the document ("Unlisted team" when unlisted)
#   author              the team that loaded it and reported
#   context.related     the shared Bundle on this board
#   content.attachment  the screenshot by URL (never inline data), or the report JSON when
#                       there is no screenshot
#   extension           interop-outcome: loaded, loaded_with_issues or failed_to_load
require_relative 'fhir_mapper'

module InfernoPlatformTemplate
  module ResultsBoard
    module FhirMapper
      module_function

      def document_reference(row, base_url)
        report = Presenter.report(row, base_url)
        attachment =
          if report[:screenshot]
            { contentType: report[:screenshot][:contentType], url: report[:screenshot][:url],
              size: report[:screenshot][:bytes], title: 'Screenshot of the document loaded in the reporting system' }
          else
            { contentType: 'application/json', url: report[:url], title: 'Exchange report' }
          end
        {
          resourceType: 'DocumentReference',
          id: report[:id],
          extension: [{ url: "#{EXT}/interop-outcome", valueCode: report[:outcome] }],
          identifier: [{ system: "#{BASE_URL}/report", value: report[:id] }],
          status: 'current',
          type: { text: 'Interop exchange report (unscored)' },
          date: report[:createdAt],
          author: [{ display: team_display(report[:team]) }],
          custodian: { display: team_display(report[:documentTeam]) },
          description: [report[:outcome].tr('_', ' '), report[:note]].compact.reject(&:empty?).join(': '),
          content: [{ attachment: attachment }],
          context: { related: [{ reference: Presenter.bundle_url(base_url, report[:documentId]) }] }
        }
      end

      def team_display(team)
        return 'Unknown team' if team.nil?
        return 'Unlisted team' unless team[:listed]

        [team[:name], team[:product]].compact.join(', ')
      end
    end
  end
end
