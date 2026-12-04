# rake board:archive[event,out_dir]: a self-contained static copy of an event, so the
# service can go and the result stays readable.
#
#   index.html               the event, notice, rules, ranked leaderboard with breakdowns,
#                            and the exchange with its reports and screenshots; plain HTML,
#                            no script, no API
#   event.json, leaderboard.json, exchange.json, reports.json
#   documents/<id>.json      each shared document
#   screenshots/<id>.<ext>   each report screenshot
#
# Everything is written from Presenter output, so the archive carries exactly what the
# API serves (no token digests, no session references, no unlisted team names), with URLs
# rewritten to the files beside it. It has no write paths and no tokens. Practice attempts
# are not archived: the archive is the event board.
require 'cgi'
require 'fileutils'
require 'json'

module InfernoPlatformTemplate
  module ResultsBoard
    class EventArchive
      def initialize(event:, out_dir:, store: Store.new, now: Time.now)
        @event = event
        @out = out_dir
        @store = store
        @now = now
      end

      # Returns the list of files written, relative to out_dir.
      def write
        FileUtils.mkdir_p(File.join(@out, 'documents'))
        FileUtils.mkdir_p(File.join(@out, 'screenshots'))
        written = []
        event = Presenter.event(@event, '', @now).except(:pages, :registrationOpen, :submissionsOpen)
        leaderboard = Presenter.leaderboard(@event, @store.standings(@event.id, practice: false), '', @now)
        leaderboard.delete(:eventUrl)

        document_rows = @store.shared_documents(@event.id, practice: false, limit: nil)
        report_rows = @store.event_reports(@event.id, practice: false, limit: nil)
        documents = document_rows.map do |row|
          count = report_rows.count { |report| report[:document_id] == row[:id] }
          Presenter.document(row, '', report_count: count)
                   .merge(bundleUrl: "documents/#{row[:public_id]}.json")
                   .except(:reportsUrl)
        end
        reports = report_rows.map { |row| archived_report(row) }

        document_rows.each do |row|
          written << file("documents/#{row[:public_id]}.json", @store.document_content(row[:id]))
        end
        report_rows.each do |row|
          shot = @store.screenshot(row[:public_id])
          next if shot.nil? || !Screenshot::TYPES.key?(shot[:screenshot_type])

          written << file("screenshots/#{row[:public_id]}.#{Screenshot::TYPES[shot[:screenshot_type]]}",
                          shot[:screenshot].to_s.b)
        end
        written << file('event.json', JSON.pretty_generate(event))
        written << file('leaderboard.json', JSON.pretty_generate(leaderboard))
        written << file('exchange.json', JSON.pretty_generate(documents: documents, exchangeNote: EXCHANGE_UNSCORED))
        written << file('reports.json', JSON.pretty_generate(reports: reports))
        written << file('index.html', html(event, leaderboard, documents, reports))
        written
      end

      private

      def archived_report(row)
        report = Presenter.report(row, '').except(:url, :documentReferenceUrl)
        if report[:screenshot]
          ext = Screenshot::TYPES[report[:screenshot][:contentType]]
          report[:screenshot] = report[:screenshot].merge(url: "screenshots/#{report[:id]}.#{ext}")
        end
        report
      end

      def file(name, content)
        File.binwrite(File.join(@out, name), content)
        name
      end

      def h(text)
        CGI.escapeHTML(text.to_s)
      end

      def team_name(team)
        return 'Unlisted team' unless team && team[:listed]

        "#{team[:name]} (#{team[:product]})"
      end

      def html(event, leaderboard, documents, reports)
        <<~HTML
          <!DOCTYPE html>
          <html lang="en-AU">
          <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self'; style-src 'unsafe-inline'">
          <title>#{h(event[:name])}: archive</title>
          <style>
            body { font-family: system-ui, sans-serif; max-width: 1080px; margin: 0 auto; padding: 1rem; color: #222; }
            table { border-collapse: collapse; width: 100%; font-size: 0.9rem; }
            th, td { text-align: left; border-bottom: 1px solid #ccc; padding: 0.3rem 0.5rem; vertical-align: top; }
            .notice { border-left: 4px solid #555; padding: 0.5rem 1rem; background: #f4f4f4; }
            .num { text-align: right; font-variant-numeric: tabular-nums; }
            img { max-width: 240px; border: 1px solid #ccc; }
          </style>
          </head>
          <body>
          <h1>#{h(event[:name])}</h1>
          <p>Archived copy. Event window #{h(event[:startsAt])} to #{h(event[:endsAt])}. Suites: #{h(event[:suites].join(', '))}.</p>
          #{event[:archiveNote] ? "<p>#{h(event[:archiveNote])}</p>" : ''}
          #{event[:description] ? "<p>#{h(event[:description])}</p>" : ''}
          <p class="notice"><strong>A connectathon game.</strong> #{h(EVENT_GAME)}</p>
          <p class="notice"><strong>About these results.</strong> #{h(NOTICE)}</p>
          <h2>Leaderboard</h2>
          #{leaderboard_table(leaderboard)}
          <h2>Rules</h2>
          <ul>#{event[:rules].map { |rule| "<li>#{h(rule)}</li>" }.join}</ul>
          <h2>Interop exchange</h2>
          <p>#{h(EXCHANGE_UNSCORED)}</p>
          #{exchange_html(documents, reports)}
          <p>Data files: <a href="event.json">event.json</a>, <a href="leaderboard.json">leaderboard.json</a>,
          <a href="exchange.json">exchange.json</a>, <a href="reports.json">reports.json</a>.</p>
          </body>
          </html>
        HTML
      end

      def leaderboard_table(leaderboard)
        return '<p>No listed team has a scored attempt.</p>' if leaderboard[:teams].empty?

        rows = leaderboard[:teams].map do |team|
          b = team[:breakdown] || {}
          ms = b['mustSupport']
          sections = b['sections']
          detail = if team[:score]
                     "base #{b['base']}; sections #{sections['count']} for #{sections['points']}; " \
                       "must-support #{ms['passedWithData']} of #{ms['total']} for #{ms['points']}"
                   else
                     'No scored attempt'
                   end
          "<tr><td class=\"num\">#{h(team[:rank] || '')}</td><td>#{h(team_name(team[:team]))}" \
            "#{team.dig(:team, :synthetic) ? ' <em>synthetic</em>' : ''}</td><td class=\"num\">#{h(team[:score] || '')}</td>" \
            "<td>#{h(team[:pathLabel] || '')}</td><td>#{h(detail)}</td><td class=\"num\">#{h(team[:attempts])}</td>" \
            "<td>#{h(team[:reachedAt] || '')}</td><td>#{h([team.dig(:kit, :name), team.dig(:kit, :version)].compact.join(' '))}</td></tr>"
        end
        '<table><thead><tr><th>Rank</th><th>Team</th><th>Score</th><th>Path</th><th>Breakdown</th><th>Attempts</th>' \
          "<th>Score reached</th><th>Kit</th></tr></thead><tbody>#{rows.join}</tbody></table>"
      end

      def exchange_html(documents, reports)
        return '<p>No documents were shared.</p>' if documents.empty?

        documents.map do |document|
          sections = document[:sections]
          names = Array(sections['known']).map { |section| section['name'] }
          mine = reports.select { |report| report[:documentId] == document[:id] }
          items = mine.map do |report|
            shot = report[:screenshot] ? "<br><a href=\"#{h(report[:screenshot][:url])}\"><img src=\"#{h(report[:screenshot][:url])}\" alt=\"Screenshot from #{h(team_name(report[:team]))}\"></a>" : ''
            "<li>#{h(team_name(report[:team]))}: #{h(report[:outcome].tr('_', ' '))}" \
              "#{report[:note] ? " (#{h(report[:note])})" : ''}#{shot}</li>"
          end
          "<h3>#{h(team_name(document[:team]))}</h3><p>#{h(sections['count'])} populated sections" \
            "#{names.any? ? ": #{h(names.join(', '))}" : ''}. #{h(document[:sizeBytes])} bytes. " \
            "<a href=\"#{h(document[:bundleUrl])}\">Download the document</a></p>" \
            "#{items.any? ? "<ul>#{items.join}</ul>" : '<p>No reports.</p>'}"
        end.join
      end
    end
  end
end
