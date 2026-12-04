require_relative 'support/results_board_support'

RSpec.describe InfernoPlatformTemplate::ResultsBoard::Badge do
  let(:now) { Time.utc(2026, 12, 4) }
  let(:row) do
    { ig_short_name: 'AU Core', ig_version: '2.0.0', kit_version: '1.5.0', scope: 'full_suite',
      status: 'published', run_finished_at: Time.utc(2026, 11, 20), expires_at: Time.utc(2027, 11, 20) }
  end

  def fill(svg)
    svg.scan(/<rect x="\d+" width="\d+" height="20" fill="([^"]+)"/).flatten.first
  end

  it 'renders a live entry in neutral blue with the IG, kit version and run month' do
    svg = described_class.render(row, now)
    expect(svg).to include('>tested with</text>', ">AU Core 2.0.0 · 1.5.0 · Nov 2026</text>")
    expect(fill(svg)).to eq(described_class::LIVE_COLOUR)
    expect(svg).not_to match(/#4c1|#97ca00|green/i)
  end

  it 'marks partial, expired, withdrawn, superseded and unknown entries' do
    expect(described_class.render(row.merge(scope: 'partial'), now)).to include("Nov 2026 · partial</text>")
    expect(fill(described_class.render(row.merge(scope: 'partial'), now))).to eq(described_class::LIVE_COLOUR)

    expired = described_class.render(row.merge(expires_at: Time.utc(2026, 12, 1)), now)
    expect(expired).to include("Nov 2026 · expired</text>")
    expect(fill(expired)).to eq(described_class::INACTIVE_COLOUR)

    expect(described_class.render(row.merge(status: 'withdrawn'), now)).to include('>withdrawn</text>')
    expect(described_class.render(row.merge(status: 'superseded'), now)).to include('>superseded</text>')
    unknown = described_class.render(nil, now)
    expect(unknown).to include('>unknown entry</text>')
    expect(fill(unknown)).to eq(described_class::INACTIVE_COLOUR)
  end

  it 'escapes every piece of text' do
    svg = described_class.render(row.merge(ig_short_name: '<script>&"x"', kit_version: "1'2"), now)
    expect(svg).not_to include('<script>')
    expect(svg).to include('&lt;script&gt;&amp;&quot;x&quot;', '1&#39;2')
  end

  describe 'route', :results_board do
    let(:middleware) do
      RB::Middleware.new(->(_env) { [404, {}, []] }, enabled: true, limiter: board_limiter)
    end

    it 'serves SVG with a short public cache lifetime and no cookie, unknown IDs included' do
      RB::DemoSeed.new(out: StringIO.new).run
      id = RB::Store.new.entries.where(status: 'published').get(:public_id)
      [id, 'unknown', 'A' * 22].each do |badge_id|
        response = board_get(middleware, "/board/badges/#{badge_id}.svg")
        expect(response.status).to eq(200)
        expect(response.headers).to include('Content-Type' => 'image/svg+xml; charset=utf-8',
                                            'Cache-Control' => 'public, max-age=300')
        expect(response.headers.keys.map(&:downcase)).not_to include('set-cookie')
        expect(response.body).to start_with('<svg ')
      end
    end
  end
end
