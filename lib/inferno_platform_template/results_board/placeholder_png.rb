# Small placeholder PNGs for the demo seed's exchange screenshots, drawn in pure Ruby: an
# RGB canvas, filled rectangles and a 5x7 block font, encoded with Zlib. Every image says
# SYNTHETIC on it, so a seeded screenshot cannot pass for a real one.
require 'zlib'

module InfernoPlatformTemplate
  module ResultsBoard
    class PlaceholderPng
      # 5x7 glyphs, one string per row, '#' = ink. Upper case, digits and a little punctuation.
      FONT = {
        'A' => %w[.###. #...# #...# ##### #...# #...# #...#], 'B' => %w[####. #...# #...# ####. #...# #...# ####.],
        'C' => %w[.###. #...# #.... #.... #.... #...# .###.], 'D' => %w[####. #...# #...# #...# #...# #...# ####.],
        'E' => %w[##### #.... #.... ####. #.... #.... #####], 'F' => %w[##### #.... #.... ####. #.... #.... #....],
        'G' => %w[.###. #...# #.... #.### #...# #...# .###.], 'H' => %w[#...# #...# #...# ##### #...# #...# #...#],
        'I' => %w[.###. ..#.. ..#.. ..#.. ..#.. ..#.. .###.], 'J' => %w[..### ...#. ...#. ...#. #..#. #..#. .##..],
        'K' => %w[#...# #..#. #.#.. ##... #.#.. #..#. #...#], 'L' => %w[#.... #.... #.... #.... #.... #.... #####],
        'M' => %w[#...# ##.## #.#.# #.#.# #...# #...# #...#], 'N' => %w[#...# ##..# #.#.# #..## #...# #...# #...#],
        'O' => %w[.###. #...# #...# #...# #...# #...# .###.], 'P' => %w[####. #...# #...# ####. #.... #.... #....],
        'Q' => %w[.###. #...# #...# #...# #.#.# #..#. .##.#], 'R' => %w[####. #...# #...# ####. #.#.. #..#. #...#],
        'S' => %w[.#### #.... #.... .###. ....# ....# ####.], 'T' => %w[##### ..#.. ..#.. ..#.. ..#.. ..#.. ..#..],
        'U' => %w[#...# #...# #...# #...# #...# #...# .###.], 'V' => %w[#...# #...# #...# #...# #...# .#.#. ..#..],
        'W' => %w[#...# #...# #...# #.#.# #.#.# #.#.# .#.#.], 'X' => %w[#...# #...# .#.#. ..#.. .#.#. #...# #...#],
        'Y' => %w[#...# #...# .#.#. ..#.. ..#.. ..#.. ..#..], 'Z' => %w[##### ....# ...#. ..#.. .#... #.... #####],
        '0' => %w[.###. #...# #..## #.#.# ##..# #...# .###.], '1' => %w[..#.. .##.. ..#.. ..#.. ..#.. ..#.. .###.],
        '2' => %w[.###. #...# ....# ...#. ..#.. .#... #####], '3' => %w[####. ....# ....# .###. ....# ....# ####.],
        '4' => %w[...#. ..##. .#.#. #..#. ##### ...#. ...#.], '5' => %w[##### #.... ####. ....# ....# #...# .###.],
        '6' => %w[.###. #.... #.... ####. #...# #...# .###.], '7' => %w[##### ....# ...#. ..#.. .#... .#... .#...],
        '8' => %w[.###. #...# #...# .###. #...# #...# .###.], '9' => %w[.###. #...# #...# .#### ....# ....# .###.],
        '(' => %w[...#. ..#.. .#... .#... .#... ..#.. ...#.], ')' => %w[.#... ..#.. ...#. ...#. ...#. ..#.. .#...],
        ':' => %w[..... ..#.. ..#.. ..... ..#.. ..#.. .....], '.' => %w[..... ..... ..... ..... ..... ..#.. ..#..],
        '-' => %w[..... ..... ..... .###. ..... ..... .....], ' ' => %w[..... ..... ..... ..... ..... ..... .....]
      }.freeze

      attr_reader :width, :height

      def initialize(width, height, background)
        @width = width
        @height = height
        @pixels = Array.new(width * height) { background }
      end

      def rect(x, y, w, h, color)
        (y...[y + h, @height].min).each do |row|
          (x...[x + w, @width].min).each { |col| @pixels[(row * @width) + col] = color if row >= 0 && col >= 0 }
        end
        self
      end

      def text(x, y, string, color, scale: 2)
        string.upcase.each_char.with_index do |char, index|
          glyph = FONT[char] || FONT[' ']
          glyph.each_with_index do |line, row|
            line.each_char.with_index do |cell, col|
              next unless cell == '#'

              rect(x + (((index * 6) + col) * scale), y + (row * scale), scale, scale, color)
            end
          end
        end
        self
      end

      def to_png
        raw = (0...@height).map do |row|
          "\x00".b + @pixels[row * @width, @width].flatten.pack('C*')
        end.join
        signature = "\x89PNG\r\n\x1A\n".b
        header = [@width, @height, 8, 2, 0, 0, 0].pack('NNCCCCC')
        signature + chunk('IHDR', header) + chunk('IDAT', Zlib::Deflate.deflate(raw)) + chunk('IEND', ''.b)
      end

      private

      def chunk(type, data)
        data = data.b
        [data.bytesize].pack('N') + type.b + data + [Zlib.crc32(type.b + data)].pack('N')
      end
    end
  end
end
