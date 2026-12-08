require_relative "spec_helper"

RSpec.describe Media::Graphics, :core do
  it "decodes UTF-8 measurement JSON even when subprocess output has a US-ASCII encoding" do
    service = described_class.new
    allow(service).to receive(:ensure_built)
    output = JSON.generate([{text: "01 · ₿ café", width: 123.5}]).force_encoding(Encoding::US_ASCII).freeze
    allow(service).to receive(:run).and_return(output)
    expect(service.measure([{text: "01 · ₿ café"}])).to eq([123.5])
  end

  it "routes JSON scenes through Swift with cue files and sparse frames" do
    service = Media::Anim.new
    allow(service).to receive(:build)
    expect(Media::Guard).to receive(:run).with(Media::Graphics::BIN, "scene.json", "--out", "frames", "--width", 320, "--height", 180, "--fps", 24, "--frames", 48, "--only", "0,24", "--data", "words=words.json").and_return('{"frames":2}')
    expect(service.render("scene.json", "frames", width: 320, height: 180, fps: 24, frames: 48, data: { words: "words.json" }, only: [0,24])["frames"]).to eq(2)
  end

  it "rejects removed JavaScript scenes without launching a process" do
    service = Media::Anim.new
    expect(service).not_to receive(:run)
    expect(Media::Guard).not_to receive(:run)
    expect { service.render("scene.js", "frames", width: 320, height: 180, fps: 24, frames: 48) }.to raise_error(ArgumentError, /JavaScript rendering has been removed/)
  end

  it "passes video options as separate argv values and propagates renderer failures" do
    service = described_class.new
    allow(service).to receive(:build)
    expect(Media::Guard).to receive(:run).with(described_class::BIN, "scene with spaces.json", "--out", "out.mov", "--width", 320, "--height", 180, "--fps", 29.97, "--frames", 60,
      "--plate", "plate with spaces.mp4", "--audio", "song.m4a", "--codec", "prores4444", "--data", "words=word cues.json").and_raise(Media::CommandError, "fixture")
    expect { service.render("scene with spaces.json", "out.mov", width: 320, height: 180, fps: 29.97, frames: 60, plate: "plate with spaces.mp4", audio: "song.m4a", codec: "prores4444", data: { words: "word cues.json" }) }.to raise_error(Media::CommandError, "fixture")
  end

  it "renders a frame window and named windows of one timeline scene sequentially, as EDL overlay entries" do
    service = described_class.new
    allow(service).to receive(:build)
    base = ["--width", 1920, "--height", 1080, "--fps", 30, "--frames", 240]
    tail = ["--codec", "prores4444", "--supersample", 2]
    with_workspace do
      expect(Media::Guard).to receive(:run).with(described_class::BIN, "overlay.json", "--out", "./hook.mov", *base, *tail, "--to", 90).ordered.and_return('{"frames":90}')
      expect(Media::Guard).to receive(:run).with(described_class::BIN, "overlay.json", "--out", "./end.mov", *base, "--from", 180, *tail, "--to", 240).ordered.and_return('{"frames":60}')
      entries = service.windows("overlay.json", { "hook" => [0, 3], "end" => [6, 8] }, ".")
      expect(entries).to eq([{ "name" => "hook", "source" => "./hook.mov", "at" => 0.0, "duration" => 3.0, "frames" => 90 },
                             { "name" => "end", "source" => "./end.mov", "at" => 6.0, "duration" => 2.0, "frames" => 60 }])
      expect { service.windows("overlay.json", { "hook" => [0, 3] }, ".", only: ["nope"]) }.to raise_error(ArgumentError, /Unknown window/)
      expect { service.render("s.json", "o.mov", width: 64, height: 32, fps: 24, frames: 48, from: 30, to: 20) }.to raise_error(ArgumentError, /from < to/)
    end
  end

  it "sizes title plates from measured text widths and anchors graphics to transcript words" do
    allow_any_instance_of(described_class).to receive(:measure) { |_, items| items.map { |i| i[:text].size * 10.0 } }
    Media::Titles::WIDTHS.clear
    pill = Media::Titles.pill("SPEAKER", 960, 80, 1.0, 5.0, size: 40)
    plate, label = pill.fetch("children")
    expect(plate.values_at("width", "height", "x")).to eq([70 + 70 * 0.95, 70.0, 960 - (70 + 70 * 0.95) / 2])
    expect(label.values_at("text", "align", "x")).to eq(["SPEAKER", "center", 960])
    expect(pill.dig("tracks", "opacity").first).to eq([1.0, 0])
    expect(Media::Titles.callout("3x faster", 64, 868, 2, 4, color: "#7ff0d6").fetch("children").first["width"]).to eq(150.0)
    expect(Media::Titles.slam_text("GO", 100, 500, 100).values_at("y", "anchor", "entrance")).to eq([465.0, [0, -35.0], "slam"])
    expect(Media::Titles.subtitles([[0.2, 2.6, "Happy birthday"]]).size).to eq(1)
    transcript = file("words.json")
    json(transcript, chunks: [{ text: " The", timestamp: [0.1, 0.3] }, { text: " platform.", timestamp: [1.42, 1.9] }])
    expect(Media::Titles.word_at(transcript, "Platform", 0.05)).to eq(1.47)
    expect { Media::Titles.word_at(transcript, "missing") }.to raise_error(ArgumentError, /No word/)
  end
end

RSpec.describe "Native graphics package", :swift do
  it "measures Unicode titles from a library caller with a US-ASCII default encoding" do
    script = <<~RUBY
      # encoding: UTF-8
      require #{File.join(RT, "lib/media/titles").inspect}
      abort "Expected US-ASCII" unless Encoding.default_external == Encoding::US_ASCII
      puts Media::Titles.width("01 · ₿ café 音楽", 40)
    RUBY
    out, err, status = Open3.capture3({"LANG" => "C", "LC_ALL" => "C"}, RbConfig.ruby, "-EUS-ASCII", "-e", script)
    expect(status.success?).to be(true), err
    expect(Float(out)).to be > 0
  end

  it "measures text with Core Text and renders named windows of a scene as separate alpha movies" do
    stdout, err, status = cli("graphics:measure[AvenirNext-Bold,40,3]", env: { "TEXT" => "SPEAKER NAME, [ROLE]" })
    expect(status.success?).to be(true), err
    long = JSON.parse(stdout).fetch("width")
    expect(long).to be > Media::Graphics.new.measure([{ text: "SPEAKER", font: "AvenirNext-Bold", size: 40, tracking: 3 }]).first
    expect(long).to be_between(300, 700)
    expect { Media::Graphics.new.measure([{ text: "x", font: "NoSuchFont-Bold" }]) }.to raise_error(Media::CommandError, /Font not installed/)
    scene = file("timeline.json")
    json(scene, Media::Titles.scene([{ type: "rect", x: 0, y: 0, width: 32, height: 16, fill: "#ffffff", start: 1.0, end: 2.0 }]))
    json(file("windows.json"), early: [0, 0.5], late: [1.0, 2.0])
    dir = file("windows")
    stdout, err, status = cli("graphics:windows[#{scene},#{file("windows.json")},#{dir},64,32,24]", env: { "SUPERSAMPLE" => "1" })
    expect(status.success?).to be(true), err
    expect(JSON.parse(stdout).map { |e| e.values_at("name", "at", "duration", "frames") }).to eq([["early", 0.0, 0.5, 12], ["late", 1.0, 1.0, 24]])
    alpha = lambda do |name|
      expect(ff.summary(File.join(dir, "#{name}.mov")).dig(:video, :codec)).to eq("prores")
      ff.run("ffmpeg", "-v", "error", "-i", File.join(dir, "#{name}.mov"), "-frames:v", "1", "-pix_fmt", "rgba", "-f", "rawvideo", "-", quiet: true).getbyte(3)
    end
    expect([alpha.("early"), alpha.("late")]).to eq([0, 255]) # scene times stay absolute inside a window
    _, err, status = cli("graphics:windows[#{scene},#{file("windows.json")},#{dir},64,32,24,late]", env: { "SUPERSAMPLE" => "1" })
    expect(status.success?).to be(false)
    expect(err).to include("Output already exists")
    _, err, status = cli("graphics:windows[#{scene},#{file("windows.json")},#{dir},64,32,24,late]", env: { "SUPERSAMPLE" => "1", "FORCE" => "1" })
    expect(status.success?).to be(true), err
  end

  it "renders ProRes titles through the CLI with alpha, sequentially by default and in explicit parallel chunks" do
    scene = file("alpha.json")
    json(scene, version: 1, nodes: [{ type: "rect", x: 16, y: 8, width: 32, height: 16, fill: "#ffffff" }])
    [nil, "2"].each do |jobs|
      out = file(jobs ? "parallel.mov" : "default.mov")
      stdout, err, status = cli("graphics:render[#{scene},#{out},48,64,32,24]", env: { "CODEC" => "prores4444", "JOBS" => jobs })
      expect(status.success?).to be(true), err
      report = JSON.parse(stdout)
      expect(report["frames"]).to eq(48)
      if jobs
        expect(report["jobs"]).to eq(2)
      else
        expect(report).not_to have_key("jobs")
      end
      info = ff.summary(out)
      expect(info.dig(:video, :codec)).to eq("prores")
      expect(info.dig(:video, :frames)).to eq(48)
      rgba = ff.run("ffmpeg", "-v", "error", "-i", out, "-vf", "select=eq(n\\,24)", "-frames:v", "1", "-pix_fmt", "rgba", "-f", "rawvideo", "-", quiet: true)
      expect(rgba.getbyte(3)).to eq(0)
      expect(rgba.getbyte((16 * 64 + 32) * 4 + 3)).to eq(255)
      expect(File.exist?("#{out}.parts")).to be(false)
    end
  end

  it "passes geometry, animation, alpha, GPU, and native video round-trip tests" do
    package = Media::Graphics::PACKAGE
    expect(Media::Shell.new.run("swift", "test", "--package-path", package)).to include("0 failures")
  end

  it "renders sparse JSON overlay frames through the existing Anim interface" do
    scene = File.join(Media::Graphics::PACKAGE, "examples", "overlay.json")
    result = Media::Anim.new.render(scene, file("native"), width: 320, height: 180, fps: 24, frames: 48, only: [0, 24, 47])
    expect(result["frames"]).to eq(3)
    expect(Dir[File.join(file("native"), "*.png")].map { |f| File.basename(f) }).to contain_exactly("0000.png", "0024.png", "0047.png")
    coverage = magick.alpha_coverage(file("native/0024.png"))
    expect(coverage).to be_between(0.01, 0.5)
  end
end
