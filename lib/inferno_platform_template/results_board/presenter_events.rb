# Presenter's event-mode half: event rows to public JSON. Still the single allowlist for
# board output, so the API, the pages and the static archive all read events through it.
# Never named: internal row IDs, token digests, session references, the stored summary
# JSON, and the names of teams that chose not to be listed.
require 'json'
require_relative 'presenter'

module InfernoPlatformTemplate
  module ResultsBoard
    module Presenter
      STATE_TEXT = {
        'scored' => 'Scored. Your standing is your best scored attempt; a lower attempt never replaces it.',
        'failed' => 'Not scored: a required test in the scored path failed or errored, so this attempt is worth 0 ' \
                    'points. Your earlier best, if any, stands. Fix the document and submit a new session.',
        'not_validated' => 'Not scored: the document was not validated in this run, or a required check was omitted or ' \
                           'skipped, so this attempt is worth 0 points. Run the group with AU PS Bundle Validation ticked ' \
                           'in Validate Against, and submit the new session. Your earlier best, if any, stands.',
        'unscored_retry' => 'Unscored, please retry: the validator or terminology server failed during this run, ' \
                            'which is not your fault. The attempt is worth nothing and does not replace your best. ' \
                            'Run the session again and resubmit.'
      }.freeze
      PATH_LABELS = {
        'generated' => 'Generated with $summary from the live endpoint',
        'retrieved' => 'Retrieved from the live endpoint',
        'pasted' => 'Pasted bundle'
      }.freeze
      MUST_SUPPORT_LABEL = 'Kit must-support tests in the scored path that passed with every must-support element ' \
                           'present (a pass with a kit warning about a missing element does not count).'.freeze

      module_function

      def event_url(base_url, event_id, page = nil)
        "#{base_url}/board/event/#{page ? "#{page}/" : ''}?id=#{event_id}"
      end

      def event(event, base_url, now = Time.now)
        {
          id: event.id, name: event.name, description: event.description, link: event.link,
          state: event.state(now), practice: event.practice?(now),
          startsAt: iso(event.starts_at), endsAt: iso(event.ends_at), practiceEnds: iso(event.practice_ends),
          suites: event.suites, registrationCodeRequired: event.code_required ? true : false,
          registrationOpen: event.open_for_registration?(now) && (!event.code_required || !event.registration_code.nil?),
          submissionsOpen: event.open_for_attempts?(now),
          interop: event.interop, archived: event.archived, archiveNote: event.archive_note,
          points: event.points, rules: event_rules(event), mustSupportMeasure: MUST_SUPPORT_LABEL,
          notice: NOTICE, game: EVENT_GAME, exchangeNote: EXCHANGE_UNSCORED,
          pages: {
            board: event_url(base_url, event.id), exchange: event_url(base_url, event.id, 'exchange'),
            join: event_url(base_url, event.id, 'join'), submit: event_url(base_url, event.id, 'submit')
          }
        }
      end

      # The rules in plain words, from the event's own point values.
      def event_rules(event)
        p = event.points
        [
          "A passing document the kit generated with $summary from your live endpoint earns #{p['generated']} points; " \
          "one the kit retrieved from your live endpoint earns #{p['retrieved']}; a pasted bundle earns #{p['pasted']}. " \
          'If a session ran more than one of these, the highest-value path that passed is scored.',
          'Any failed or errored required test in the scored path makes the attempt worth 0 points.',
          'The scored path\'s AU PS Bundle validation test must pass: a run with AU PS Bundle Validation unticked, or ' \
          'with another required check omitted or skipped, is not validated and worth 0 points.',
          'If the validator or terminology server fails during your run, the attempt is unscored: it is worth nothing, ' \
          'never replaces your best, and you should run it again.',
          "Each distinct Composition section with at least one entry that resolves inside the Bundle adds " \
          "#{p['per_section']} points, up to #{p['sections_cap']}. Sections count once per section code; an " \
          'emptyReason, a display-only entry or a dangling reference does not count.',
          "Must-support coverage adds up to #{p['must_support_max']} points: the share of the kit's must-support tests " \
          'in the scored path that passed with every must-support element present.',
          'There are no points per resource.',
          'Your standing is your best scored attempt. Ties go to the team that reached the score first, so a retry never ' \
          'costs a place.',
          'The interop exchange is unscored.'
        ]
      end

      # What everyone may see of a team. An unlisted team is "Unlisted team", with no name.
      def team_public(team)
        return nil if team.nil?
        return { listed: false, name: nil, product: nil, synthetic: team[:synthetic] ? true : false } unless team[:listed]

        { listed: true, name: team[:organisation], product: team[:product], synthetic: team[:synthetic] ? true : false }
      end

      # What a team sees of itself, with its token.
      def team_private(team)
        {
          id: team[:public_id], name: team[:organisation], product: team[:product], listed: team[:listed] ? true : false,
          synthetic: team[:synthetic] ? true : false, registeredAt: iso(team[:registered_at])
        }
      end

      def breakdown(row)
        JSON.parse(row[:breakdown_json])
      end

      def attempt(row)
        {
          id: row[:public_id], submittedAt: iso(row[:submitted_at]), practice: row[:practice] ? true : false,
          state: row[:state], explanation: STATE_TEXT[row[:state]], path: row[:path], pathLabel: PATH_LABELS[row[:path]],
          score: row[:score], breakdown: breakdown(row),
          suite: { id: row[:suite_id], title: row[:suite_title] }, igVersion: row[:ig_version],
          kit: { name: row[:kit_name], version: row[:kit_version] },
          infernoCoreVersion: row[:inferno_core_version], validator: row[:validator],
          evidenceDigest: row[:evidence_digest]
        }
      end

      # One leaderboard row (EventScoring.standings row). Only listed teams reach here.
      def standing(row)
        best = row[:best]
        latest = row[:latest]
        {
          rank: row[:rank], team: team_public(row[:team]),
          score: best ? best[:score] : nil, path: best&.[](:path), pathLabel: best && PATH_LABELS[best[:path]],
          breakdown: best ? breakdown(best) : nil, reachedAt: best ? iso(best[:submitted_at]) : nil,
          attempts: row[:attempt_count],
          latestState: latest&.[](:state), latestUnscored: latest ? latest[:state] == 'unscored_retry' : false,
          kit: best && { name: best[:kit_name], version: best[:kit_version] },
          suite: best && { id: best[:suite_id], title: best[:suite_title] }, igVersion: best&.[](:ig_version),
          infernoCoreVersion: best&.[](:inferno_core_version), validator: best&.[](:validator),
          evidenceDigest: best&.[](:evidence_digest)
        }
      end

      # Ranks are computed over every listed team; at most Store::LIST_LIMIT rows are listed.
      def leaderboard(event, standings, base_url, now = Time.now)
        listed = standings.select { |row| row[:team][:listed] }
        ranked = 0
        rows = listed.map do |row|
          # Ranks among listed teams only: an unlisted team never takes a visible place.
          ranked += 1 if row[:rank]
          standing(row).merge(rank: row[:rank] ? ranked : nil)
        end.first(Store::LIST_LIMIT)
        {
          event: { id: event.id, name: event.name, state: event.state(now), practice: event.practice?(now) },
          board: event.practice?(now) ? 'practice' : 'event',
          order: 'ranked by best score, ties to whoever reached the score first',
          game: EVENT_GAME, notice: NOTICE, rules: event_rules(event), mustSupportMeasure: MUST_SUPPORT_LABEL,
          teams: rows, unlistedTeams: standings.count { |row| !row[:team][:listed] },
          eventUrl: event_url(base_url, event.id)
        }
      end

      def bundle_url(base_url, public_id)
        "#{base_url}/board/fhir/Bundle/#{public_id}"
      end

      def report_url(base_url, event_id, public_id)
        "#{base_url}/board/api/events/#{event_id}/reports/#{public_id}"
      end

      def screenshot_url(base_url, event_id, public_id)
        "#{report_url(base_url, event_id, public_id)}/screenshot"
      end

      def document(row, base_url, report_count: nil)
        {
          id: row[:public_id], team: team_public(row[:team]), status: row[:status],
          practice: row[:practice] ? true : false, sharedAt: iso(row[:shared_at]), sizeBytes: row[:size_bytes],
          sections: JSON.parse(row[:sections_json]),
          bundleUrl: bundle_url(base_url, row[:public_id]),
          reportsUrl: "#{base_url}/board/api/events/#{row[:event_id]}/reports?document=#{row[:public_id]}",
          reportCount: report_count
        }
      end

      def report(row, base_url)
        screenshot = row[:screenshot_type] && {
          url: screenshot_url(base_url, row[:event_id], row[:public_id]),
          contentType: row[:screenshot_type], bytes: row[:screenshot_bytes]
        }
        {
          id: row[:public_id], documentId: row.dig(:document, :public_id), documentStatus: row.dig(:document, :status),
          team: team_public(row[:team]), documentTeam: team_public(row[:document_team]),
          outcome: row[:outcome], note: row[:note], createdAt: iso(row[:created_at]),
          practice: row[:practice] ? true : false, screenshot: screenshot,
          url: report_url(base_url, row[:event_id], row[:public_id]),
          documentReferenceUrl: "#{base_url}/board/fhir/DocumentReference/#{row[:public_id]}"
        }
      end
    end
  end
end
