require "json"
require "etc"
require "tmpdir"
require_relative "shell"
require_relative "ffmpeg"
require_relative "guard"

module Media
  # Footage editing through the native Swift editor (tools/edit, `medit`): per-source analysis (stabilization path,
  # flicker tiles, exposure/color stats, Vision people boxes), subject tracks, EDL renders, review stills and sheets.
  class Edit < Shell
    PACKAGE = File.expand_path("../../tools/edit", __dir__)
    BIN = File.join(PACKAGE, ".build", "release", "medit")

    def build
      run("swift", "build", "-c", "release", "--package-path", PACKAGE)
      { path: BIN }
    end

    # One pass over a source -> analysis JSON. region: "x0,y0,x1,y1" (normalized) restricts stabilization to static scenery;
    # detect_region: stage crop where people detection runs at higher resolution (far speakers).
    def analyze(source, out, region: nil, detect_region: nil, detect_every: nil, from: nil, to: nil)
      ensure_built
      args = [source, "--out", out]
      args += ["--register-region", region] if region
      args += ["--detect-region", detect_region] if detect_region
      args += ["--detect-every", detect_every] if detect_every
      args += ["--from", from] if from
      args += ["--to", to] if to
      heavy { JSON.parse(Guard.run(BIN, "analyze", *args).lines.last) }
    end

    # Picks the speaker among the analysis' people boxes and writes a world-space track (stabilization removed;
    # space: "frame" keeps raw frame coordinates, for clips rendered with stabilize 0):
    # {"samples": [[t, x, y, w, h], ...]} normalized, top-left. seed: "x,y" normalized source point near the subject at
    # the start; stage: [ymin, ymax] band for the box center; size: [hmin, hmax] box height range; max_aspect: widest
    # width/height (in pixels) kept, which drops audience heads and shoulders in the foreground.
    def track(analysis, out, seed: nil, stage: [0.12, 0.85], size: [0.06, 0.75], max_speed: 0.6, max_aspect: 0.5, space: "world")
      a = JSON.parse(File.read(analysis))
      w, h, shift, times = a["width"].to_f, a["height"].to_f, a["shift"], a["times"]
      candidates = a["people"].map do |p|
        sx, sy = space == "frame" ? [0, 0] : shift[p["f"]]
        boxes = p["boxes"].filter_map do |x, y, bw, bh, conf|
          cy = y + bh / 2
          next unless bh.between?(*size) && cy.between?(*stage) && conf > 0.15 && bw * w <= max_aspect * bh * h
          [x - sx / w, y - sy / h, bw, bh, conf]
        end
        [p["t"], boxes]
      end
      prev = seed&.split(",")&.map(&:to_f)
      unless prev # most confident early box, preferring the frame's middle
        early = candidates.first(30).flat_map { |_, boxes| boxes }
        raise "No person found in the first detections of #{analysis}; pass SEED=x,y" if early.empty?
        best = early.max_by { |x, _y, bw, _bh, conf| conf - (x + bw / 2 - 0.5).abs }
        prev = [best[0] + best[2] / 2, best[1] + best[3] / 2]
      end
      last_t = candidates.first&.first || 0
      samples = []
      gaps = 0
      candidates.each do |t, boxes|
        reach = 0.05 + max_speed * (t - last_t)
        pick = boxes.min_by { |x, y, bw, bh, _| Math.hypot(x + bw / 2 - prev[0], (y + bh / 2 - prev[1]) * 0.6) }
        if pick && Math.hypot(pick[0] + pick[2] / 2 - prev[0], (pick[1] + pick[3] / 2 - prev[1]) * 0.6) <= reach
          samples << [t, *pick.first(4).map { |v| v.round(4) }]
          prev = [pick[0] + pick[2] / 2, pick[1] + pick[3] / 2]
          last_t = t
        else
          gaps += 1
        end
      end
      FileUtils.mkdir_p(File.dirname(out))
      File.write(out, JSON.generate({ "source" => a["source"], "analysis" => analysis, "space" => space, "samples" => samples }))
      { out: out, samples: samples.size, detections: candidates.size, gaps: gaps, span: [times.first, times.last] }
    end

    # Face tools are not part of the default workflow: use them when the brief asks for them or needs them (naming people
    # from crops, a subject edit:track cannot follow), not on every edit.
    # Face boxes of still images through medit (Apple Vision, tiled so 60–150 px faces in 4K wides are found):
    # { path => [{ "x", "y", "w", "h", "conf" }, ...] } in pixels, top-left origin, largest first.
    def faces(images, tiles: 3, min: 40)
      ensure_built
      JSON.parse(run(BIN, "faces", *images, "--tiles", tiles, "--min", min, quiet: true).lines.last).fetch("faces")
    end

    # A padded square crop per detected face → dir/<image>_<n>.jpg, for identifying who is who at intake.
    def face_crops(detections, dir, pad: 2.0, size: 512)
      FileUtils.mkdir_p(dir)
      detections.flat_map do |image, boxes|
        boxes.each_with_index.map do |f, i|
          side = ([f["w"], f["h"]].max * pad).round
          x, y = (f["x"] + f["w"] / 2 - side / 2).round, (f["y"] + f["h"] / 2 - side / 2).round
          out = File.join(dir, "#{File.basename(image, ".*")}_#{i + 1}.jpg")
          run("magick", image, "-crop", format("%dx%d%+d%+d", side, side, x, y), "+repage", "-resize", "#{size}x#{size}", "-quality", "90", out, quiet: true)
          out
        end
      end
    end

    # Subject track from FACE detections, for people body detection cannot follow (a speaker seen over a seated
    # audience, where only head and shoulders are visible; group shots at an event). Samples full-resolution frames
    # every `step` s, detects faces and follows the one nearest to seed ("x,y", normalized frame point at `from`).
    # Writes a FRAME-space track ({"space":"frame","samples":[[t,x,y,w,h],...]}) for clips rendered with stabilize 0;
    # the box is the face grown to a head-and-shoulders bust, so camera `fit` means bust height / crop height.
    # Without a seed it returns the faces of the first sampled frame, to choose one.
    def face_track(source, out, seed: nil, from: 0.0, to: nil, step: 0.5, tiles: 4, min: 45, reach: 0.05)
      dur = FFmpeg.new.summary(source)[:duration].to_f
      to = [to || dur, dur].min
      Dir.mktmpdir("facetrack") do |dir|
        span = seed ? to - from : step
        heavy { run("ffmpeg", "-nostdin", "-v", "error", "-y", "-ss", from, "-t", span, "-i", source, "-vf", "fps=#{1.0 / step}", "-q:v", "3", File.join(dir, "%05d.jpg")) }
        frames = Dir[File.join(dir, "*.jpg")].sort
        raise CommandError, "No frames in #{source} from #{from} s" if frames.empty?
        frame = FFmpeg.new.summary(frames.first)[:video] # the extracted frame, so phone rotation is already applied
        w, h = frame[:w].to_f, frame[:h].to_f
        found = heavy { faces(frames, tiles: tiles, min: min) }
        norm = frames.map { |f| found.fetch(f, []).map { |b| [(b["x"] + b["w"] / 2) / w, (b["y"] + b["h"] / 2) / h, b["w"] / w, b["h"] / h, b["conf"]] } }
        unless seed
          return { faces: norm.first.map { |cx, cy, fw, _fh, conf| { seed: "#{cx.round(3)},#{cy.round(3)}", face_px: (fw * w).round, conf: conf } },
                   at: from, next: "pass SEED=x,y of the subject" }
        end
        samples = self.class.follow_faces(norm, seed: seed.to_s.split(",").map(&:to_f), from: from, step: step, reach: reach)
        raise CommandError, "No face followed from seed #{seed} in #{source}; list the faces by leaving SEED out" if samples.empty?
        FileUtils.mkdir_p(File.dirname(out))
        File.write(out, JSON.generate({ "source" => source, "space" => "frame", "kind" => "face", "samples" => self.class.bust_track(samples) }))
        expected = ((to - from) / step).floor
        xs, ys = samples.map { |s| s[1] }, samples.map { |s| s[2] }
        { out: out, samples: samples.size, expected: expected, gaps: expected - samples.size, x_range: xs.minmax.map { |v| v.round(3) },
          y_range: ys.minmax.map { |v| v.round(3) }, face_px: (samples.sum { |s| s[3] } / samples.size * w).round }
      end
    end

    # frames: per sampled frame, the faces as [cx, cy, w, h] (normalized). Follows one face from seed [x, y] by
    # continuity (nearest centre within reach, similar size) and median-filters single-frame jumps to a neighbour.
    # Returns [[t, cx, cy, w, h], ...] for the frames where it was found.
    def self.follow_faces(frames, seed:, from: 0.0, step: 0.5, reach: 0.05, speed: 0.12)
      prev, last_t, size, samples = seed, from, nil, []
      frames.each_with_index do |faces, i|
        t = from + i * step
        cands = size ? faces.select { |c| c[2].between?(size * 0.6, size * 1.6) } : faces
        pick = cands.min_by { |c| Math.hypot(c[0] - prev[0], c[1] - prev[1]) }
        next unless pick && Math.hypot(pick[0] - prev[0], pick[1] - prev[1]) <= reach + speed * (t - last_t)
        prev, last_t = pick.first(2), t
        size = size ? size * 0.8 + pick[2] * 0.2 : pick[2]
        samples << [t, *pick.first(4)]
      end
      med = ->(a, b, c) { [a, b, c].sort[1] }
      samples.each_index.map do |i|
        a, b, c = samples[[i - 1, 0].max], samples[i], samples[[i + 1, samples.size - 1].min]
        [b[0], *(1..4).map { |k| med.(a[k], b[k], c[k]) }]
      end
    end

    # Face samples [[t, cx, cy, w, h]] → medit track boxes [[t, x, y, w, h]] (top-left) of the head-and-shoulders bust:
    # 2.6 × the face width, 3 × its height, starting 0.9 face heights above the face centre.
    def self.bust_track(samples)
      samples.map do |t, cx, cy, fw, fh|
        bw, bh = fw * 2.6, fh * 3.0
        [t.round(3), (cx - bw / 2).round(4), (cy - fh * 0.9).round(4), bw.round(4), bh.round(4)]
      end
    end

    # Colour continuity of a rendered EDL: the mean colour of every clip's middle frame in `video`, its warmth (R − B)
    # and luma (0–255), and how far each is from the median of the 2 × `neighbours` nearest clips. A clip more than
    # `threshold` away is flagged cold / warm: usually a shot whose white balance needs its own grade. A change of
    # scene (indoors to garden) is flagged too, so read the flags against the cut. Run it on the clean master: titles
    # and effects tint the frame.
    def tone(edl, video, threshold: 15.0, neighbours: 2)
      doc = JSON.parse(File.read(edl))
      rows = doc.fetch("clips").sort_by { |c| c["at"].to_f }.map do |c|
        dur = (c["out"].to_f - c["in"].to_f) / c.fetch("speed", 1).to_f
        t = c["at"].to_f + dur / 2
        rgb = run("ffmpeg", "-v", "error", "-ss", t.round(3), "-i", video, "-frames:v", "1", "-vf", "scale=1:1:flags=area", "-f", "rawvideo", "-pix_fmt", "rgb24", "-", quiet: true).bytes
        raise CommandError, "No frame at #{t.round(2)} s in #{video}" unless rgb.size == 3
        { at: c["at"].to_f.round(3), duration: dur.round(3), source: c["source"], rgb: rgb }
      end
      clips = self.class.tone_report(rows, threshold: threshold, neighbours: neighbours)
      { video: video, clips: clips, flagged: clips.select { |c| c[:flag] }.sort_by { |c| -c[:warmth_delta].abs }.map { |c| c.slice(:at, :source, :flag, :warmth_delta) } } # worst first
    end

    def self.tone_report(rows, threshold: 15.0, neighbours: 2)
      median = ->(xs) { s = xs.sort; s.size.odd? ? s[s.size / 2].to_f : (s[s.size / 2 - 1] + s[s.size / 2]) / 2.0 }
      measured = rows.map do |row|
        r, g, b = row[:rgb]
        row.merge(warmth: r - b, luma: (0.2126 * r + 0.7152 * g + 0.0722 * b).round(1))
      end
      measured.each_with_index.map do |row, i|
        # The 2 × neighbours nearest clips: at either end of the timeline the window shifts inwards instead of shrinking,
        # so one odd clip next to the first or last one does not make that one look like the outlier.
        near = measured.each_index.reject { |j| j == i }.min_by(neighbours * 2) { |j| [(j - i).abs, j] }.map { |j| measured[j] }
        next row.merge(warmth_delta: 0.0, luma_delta: 0.0, flag: nil) if near.empty?
        dw = (row[:warmth] - median.(near.map { |n| n[:warmth] })).round(1)
        dl = (row[:luma] - median.(near.map { |n| n[:luma] })).round(1)
        row.merge(warmth_delta: dw, luma_delta: dl, flag: dw <= -threshold ? "cold" : (dw >= threshold ? "warm" : nil))
      end
    end

    # Summary of an analysis for grading and deflicker decisions: median luma percentiles, mean color, ripple strength.
    def stats(analysis, from: nil, to: nil)
      a = JSON.parse(File.read(analysis))
      idx = a["times"].each_index.select { |i| (!from || a["times"][i] >= from) && (!to || a["times"][i] <= to) }
      med = ->(xs) { s = xs.sort; s[s.size / 2] }
      g = idx.map { |i| a["luma"][i].sum / a["luma"][i].size }
      ripple = g.each_cons(2).map { |x, y| (y - x).abs }.sum / [g.size - 1, 1].max / (g.sum / [g.size, 1].max)
      rgb = (0..2).map { |c| idx.sum { |i| a["rgb"][i][c] } / idx.size }
      { frames: idx.size, fps: a["fps"], hdr: a["hdr"],
        luma_p02: med.(idx.map { |i| a["pct"][i][0] }).round(3), luma_p50: med.(idx.map { |i| a["pct"][i][1] }).round(3),
        luma_p98: med.(idx.map { |i| a["pct"][i][2] }).round(3),
        mean_rgb_linear: rgb.map { |v| v.round(4) }, rb_ratio: (rgb[0] / rgb[2]).round(3), gb_ratio: (rgb[1] / rgb[2]).round(3),
        frame_ripple: ripple.round(4), shift_range_px: (0..1).map { |c| v = idx.map { |i| a["shift"][i][c] }; (v.max - v.min).round(1) } }
    end

    # Renders the EDL (optionally a time range). jobs > 1 renders frame-exact chunks in parallel, joins with a stream copy
    # and muxes the timeline audio once.
    def render(edl, out, from: 0.0, to: nil, audio: :edl, jobs: 1, bitrate: nil, codec: nil)
      ensure_built
      raise CommandError, "Output already exists: #{out}" if File.exist?(out)
      doc = JSON.parse(File.read(edl))
      fps = doc.fetch("fps", 30).to_f
      to ||= timeline_end(doc)
      sound = audio == :edl ? doc["audio"]&.then { |p| File.expand_path(p, File.dirname(edl)) } : audio
      first, last = (from * fps).round, (to * fps).round
      extra = []
      extra += ["--bitrate", bitrate] if bitrate
      extra += ["--codec", codec] if codec
      chunks = [jobs.to_i, MAX_JOBS, ((last - first) / (fps * 8)).floor].min
      if chunks <= 1
        args = [edl, "--out", out, "--from", first / fps, "--to", last / fps, *extra]
        args += sound ? ["--audio", sound] : ["--no-audio"]
        return heavy { JSON.parse(Guard.run(BIN, "render", *args).lines.last) }
      end
      parts = "#{out}.parts"
      FileUtils.rm_rf(parts)
      FileUtils.mkdir_p(parts)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      bounds = (0..chunks).map { |i| first + (last - first) * i / chunks }
      warn "  rendering #{last - first} frames as #{chunks} parallel chunks"
      heavy { render_chunks(bounds, edl, parts, fps, extra) }
      threads = Dir[File.join(parts, "*.mp4")].sort.map { |f| [f, nil] }
      list = File.join(parts, "list.txt")
      File.write(list, threads.map { |f, _| "file '#{File.expand_path(f)}'\n" }.join)
      joined = sound ? File.join(parts, "joined.mp4") : out
      run("ffmpeg", "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", list, "-c", "copy", joined)
      if sound
        range = File.join(parts, "range.wav")
        run("ffmpeg", "-y", "-v", "error", "-ss", (first / fps).round(6), "-i", sound, "-t", ((last - first) / fps).round(6), "-ar", "48000", range)
        run("ffmpeg", "-y", "-v", "error", "-i", joined, "-i", range, "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart", out)
      end
      FileUtils.rm_rf(parts)
      ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
      { "out" => out, "frames" => last - first, "jobs" => chunks, "ms" => ms.round, "render_fps" => ((last - first) / (ms / 1000)).round(1) }
    end

    # Fast draft of a range: half resolution, no audio processing beyond the EDL mix.
    def preview(edl, out, from:, to:, scale: 0.5, jobs: 1)
      doc = JSON.parse(File.read(edl))
      draft = "#{edl.sub(/\.json\z/, "")}.preview.json"
      doc["width"] = (doc.fetch("width", 1920) * scale / 2).round * 2
      doc["height"] = (doc.fetch("height", 1080) * scale / 2).round * 2
      File.write(draft, JSON.pretty_generate(doc))
      FileUtils.rm_f(out)
      render(draft, out, from: from, to: to, jobs: jobs, bitrate: 6_000_000)
    ensure
      FileUtils.rm_f(draft) if draft
    end

    # PNG stills at timeline times; debug adds the full source frame with crop (red), subject (green) and safe area (yellow).
    def stills(edl, dir, times, debug: false)
      ensure_built
      args = [edl, "--out", dir, "--times", times.join(",")]
      args << "--debug" if debug
      heavy { JSON.parse(Guard.run(BIN, "stills", *args).lines.last) }
    end

    def timeline_end(doc)
      return doc["duration"].to_f if doc["duration"]
      clips = doc.fetch("clips").map { |c| c["at"].to_f + (c["out"].to_f - c["in"].to_f) / c.fetch("speed", 1).to_f }
      overlays = doc.fetch("overlays", []).map { |o| o["at"].to_f + o.fetch("duration", 0).to_f }
      (clips + overlays).max
    end

    # Each medit job holds a 4K/HDR hardware decoder, GPU surfaces and ~0.4-1 GB: on a 16 GB machine several at once
    # can exhaust memory and freeze the system. A machine-wide lock serializes medit jobs across processes; parallel
    # render chunks (JOBS) are the only sanctioned concurrency and default to 1. MEDIT_LOCK=0 disables the lock.
    LOCK = File.join(Dir.tmpdir, "medit-heavy.lock")
    MAX_JOBS = [(`sysctl -n hw.memsize`.to_i / 2**30 / 12), 1].max # ~1 chunk per 12 GB RAM

    def heavy
      return yield if ENV["MEDIT_LOCK"] == "0"
      File.open(LOCK, File::CREAT | File::RDWR) do |lock|
        warn "  waiting for another medit job (#{LOCK})" unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        lock.flock(File::LOCK_EX)
        yield
      end
    end

    private

    def render_chunks(bounds, edl, parts, fps, extra)
      threads = bounds.each_cons(2).with_index.map do |(a, b), i|
        file = File.join(parts, format("%03d.mp4", i))
        t = Thread.new { Guard.run(BIN, "render", edl, "--out", file, "--from", a / fps, "--to", b / fps, "--no-audio", *extra, quiet: true) }
        t.report_on_exception = false
        t
      end
      threads.each(&:value)
    end

    def ensure_built
      sources = Dir[File.join(PACKAGE, "Sources", "**", "*.swift")] + [File.join(PACKAGE, "Package.swift")] +
                Dir[File.expand_path("../../tools/graphics/Sources/MotionGraphics/*.swift", __dir__)]
      build if !File.file?(BIN) || sources.any? { |path| File.mtime(path) > File.mtime(BIN) }
    end
  end
end
