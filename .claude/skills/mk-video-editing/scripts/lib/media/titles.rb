require "json"
require_relative "graphics"

module Media
  # Scene-building helpers for title generators (edit/titles/build_overlay.rb): each returns an mgraphics node hash.
  # Times are scene seconds (a = in, b = out); coordinates are pixels, text y is the baseline. Plates are sized from
  # Core Text widths (Graphics#measure), never from a per-character estimate.
  #
  #   include Media::Titles
  #   nodes = [pill("SPEAKER NAME", 960, 82, 2.0, 8.0), callout("3x faster", 64, 868, 4.0, 7.5, color: "#7ff0d6")]
  #   File.write("edit/titles/overlay.json", JSON.generate(scene(nodes)))
  module Titles
    BOLD, DEMI = "AvenirNext-Bold", "AvenirNext-DemiBold"
    WHITE, INK = "#ffffff", "#07090d"
    WIDTHS = {}

    module_function

    def scene(nodes) = { "version" => 1, "nodes" => nodes }

    # Opacity tracks: in and out, or in only.
    def fade(a, b, f = 0.15) = { "opacity" => [[a, 0], [a + f, 1, "outCubic"], [b - f, 1], [b, 0, "inCubic"]] }
    def appear(a, f = 0.25) = { "opacity" => [[a, 0], [a + f, 1, "outCubic"]] }

    def text(str, x, y, size, font: BOLD, fill: WHITE, align: "center", tracking: 0, **o)
      { "type" => "text", "text" => str, "x" => x, "y" => y, "size" => size, "font" => font, "fill" => fill,
        "align" => align, "tracking" => tracking }.merge(o.transform_keys(&:to_s))
    end

    # Text with a scale entrance. A node scales about its anchor, which sits at (x, y): the baseline. Moving the anchor
    # to the optical centre keeps a slammed line from growing into its neighbours.
    def slam_text(str, x, y, size, entrance: "slam", **o)
      text(str, x, y - size * 0.35, size, entrance: entrance, anchor: [0, -size * 0.35], **o)
    end

    # Measured width in px (cached; one mgraphics call per new string).
    def width(str, size, tracking = 0, font: BOLD)
      WIDTHS[[str, size, tracking, font]] ||= Graphics.new.measure([{ text: str, font: font, size: size, tracking: tracking }]).first
    end

    def plate(cx, cy, w, h, a, b, fill: INK, opacity: 0.86, radius: nil)
      { "type" => "rect", "x" => cx - w / 2.0, "y" => cy - h / 2.0, "width" => w, "height" => h, "radius" => radius || h / 2.0,
        "fill" => fill, "opacity" => opacity, "start" => a, "end" => b }
    end

    # One line on a rounded plate, centred on (cx, cy): labels, chips, name tags.
    def pill(str, cx, cy, a, b, size: 40, color: WHITE, font: BOLD, tracking: 3, h: nil, **plate_opts)
      h ||= size * 1.75
      { "type" => "group", "start" => a, "end" => b, "tracks" => fade(a, b, 0.1), "children" => [
        plate(cx, cy, width(str, size, tracking, font: font) + h * 0.95, h, a, b, **plate_opts),
        text(str, cx, cy + size * 0.35, size, font: font, fill: color, tracking: tracking)
      ] }
    end

    # Left-aligned line on a plate with an accent bar, sliding in from the left; (x, y) is the plate's top-left corner.
    def callout(str, x, y, a, b, color:, size: 34, font: BOLD, fill: WHITE, h: 70)
      w = width(str, size, 1, font: font) + 60
      { "type" => "group", "start" => a, "end" => b, "tracks" => fade(a, b, 0.12).merge("x" => [[a, -30], [a + 0.25, 0, "outCubic"]]),
        "children" => [
          { "type" => "rect", "x" => x, "y" => y, "width" => w, "height" => h, "radius" => 12, "fill" => INK, "opacity" => 0.86 },
          { "type" => "rect", "x" => x, "y" => y, "width" => 8, "height" => h, "radius" => 4, "fill" => color },
          text(str, x + 30, y + h / 2.0 + size * 0.35, size, font: font, fill: fill, align: "left", tracking: 1)
        ] }
    end

    # Subtitle lines from cues [[t0, t1, "text"], ...], centred on a plate near the bottom.
    def subtitles(cues, cx: 960, y: 980, size: 38, font: DEMI)
      cues.map do |a, b, str|
        { "type" => "group", "start" => a, "end" => b, "tracks" => fade(a, b, 0.2), "children" => [
          plate(cx, y, width(str, size, 0, font: font) + 70, size * 1.7, a, b, fill: "#000000", opacity: 0.6, radius: 6),
          text(str, cx, y + size * 0.35, size, font: font)
        ] }
      end
    end

    # Start time (s) of the first transcript word matching `word`, plus offset: anchors a graphic to a spoken word.
    # transcript is an edit:transcribe / audio:transcribe_local JSON path (chunks with text and timestamp).
    def word_at(transcript, word, offset = 0)
      norm = ->(s) { s.downcase.gsub(/[^[:alnum:]]/, "") }
      chunks = JSON.parse(File.read(transcript)).fetch("chunks")
      hit = chunks.find { |c| norm.(c["text"]) == norm.(word) } || chunks.find { |c| norm.(c["text"]).include?(norm.(word)) }
      raise ArgumentError, "No word #{word.inspect} in #{transcript}" unless hit
      (hit["timestamp"][0] + offset).round(3)
    end
  end
end
