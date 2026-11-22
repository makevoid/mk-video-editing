require_relative "spec_helper"

RSpec.describe "Face and colour-continuity helpers", :core do
  it "follows one face by continuity, ignores a nearer face of another size and drops a one-frame jump" do
    subject_face = ->(x) { [x, 0.4, 0.05, 0.07] }
    frames = [[subject_face.(0.50), [0.8, 0.4, 0.05, 0.07]],
              [subject_face.(0.51), [0.515, 0.4, 0.12, 0.16]], # a foreground head passes right next to the subject
              [[0.56, 0.4, 0.05, 0.07]],                        # single-frame jump, within reach
              [subject_face.(0.52)], [], [subject_face.(0.53)]]
    samples = Media::Edit.follow_faces(frames, seed: [0.5, 0.4], from: 10.0, step: 0.5)
    expect(samples.map(&:first)).to eq([10.0, 10.5, 11.0, 11.5, 12.5])
    expect(samples.map { |s| s[1] }).to eq([0.50, 0.51, 0.52, 0.53, 0.53]) # median of three removes the 0.56 jump
    expect(Media::Edit.follow_faces(frames, seed: [0.1, 0.9])).to be_empty
    t, x, y, w, h = Media::Edit.bust_track([[1.0, 0.5, 0.4, 0.05, 0.1]]).first
    expect([t, x, y, w, h]).to eq([1.0, 0.435, 0.31, 0.13, 0.3])
  end
  it "flags the clip whose warmth departs from its neighbours" do
    warm, cold = [128, 100, 70], [80, 100, 130]
    rows = [warm, warm, cold, warm, warm].each_with_index.map { |rgb, i| { at: i.to_f, source: "c#{i}.mov", rgb: rgb } }
    report = Media::Edit.tone_report(rows)
    expect(report.map { |c| c[:flag] }).to eq([nil, nil, "cold", nil, nil])
    expect(report[2]).to include(warmth: -50, warmth_delta: -108.0)
    expect(Media::Edit.tone_report(rows.first(1)).first).to include(flag: nil, warmth_delta: 0.0)
    expect(Media::Edit.tone_report(rows, threshold: 200).map { |c| c[:flag] }.compact).to be_empty
  end
end

RSpec.describe "Described sounds, cut-outs and continuity end to end", :media do
  it "generates described sounds with ElevenLabs Sound Effects v3 by default, Stable Audio on request, and pays again only for a new take" do
    source, audio = video(seconds: 2), tone(file("generated.wav"), duration: 1)
    name = "e2e-eleven-#{Process.pid}"
    config_dir = File.join(RT, "prompts", name); FileUtils.mkdir_p(config_dir)
    write = lambda do |sounds|
      File.write(File.join(config_dir, "sfx.yml"), YAML.dump({ "source" => source, "out" => file("eleven.mp4"), "sounds" => sounds,
                                                               "cues" => sounds.keys.map { |s| { "sound" => s, "at" => 0.5 } } }))
    end
    calls = []
    client = double("fal")
    allow(client).to receive(:run) { |endpoint, input| calls << [endpoint, input, ENV["NEW_REQUEST"]]; ["req-#{calls.size}", { "audio" => { "url" => "https://cdn.test/a" } }] }
    allow(client).to receive(:download) { |_url, path| FileUtils.cp(audio, path) }
    write.({ "cork" => { "prompt" => " A champagne cork popping. ", "duration" => 3.0 }, "hum" => { "prompt" => "low hum", "model" => "stable", "seed" => 7 } })
    expect(Media::Sfx.new(name).generate(client: client)).to eq(%w[cork hum])
    expect(calls.map(&:first)).to eq(["elevenlabs/sound-effects/v3", "fal-ai/stable-audio-3/small/sfx/text-to-audio"])
    expect(calls[0][1]).to include(text: "A champagne cork popping.", duration_seconds: 3.0, prompt_influence: 0.4)
    expect(calls[1][1]).to include(prompt: "low hum", seed: 7)
    expect(ff.summary(Media::Sfx.new(name).wav("cork")).dig(:audio, :rate)).to eq(48_000)
    expect(Media::Sfx.new(name).generate(client: client)).to be_empty # cached by description and settings
    write.({ "cork" => { "prompt" => "A champagne cork popping.", "duration" => 3.0, "take" => 2 }, "hum" => { "prompt" => "low hum", "model" => "stable", "seed" => 7 } })
    expect(Media::Sfx.new(name).generate(client: client)).to eq(%w[cork])
    expect(calls.last.last).to eq("1")     # the new take skips the receipt of the identical request…
    expect(ENV["NEW_REQUEST"]).to be_nil    # …for that request only
    expect(Media::Sfx.new(name).mix.first).to eq(file("eleven.mp4"))
  ensure
    FileUtils.rm_rf(config_dir) if config_dir
    FileUtils.rm_rf(File.join(RT, "output", name)) if name
  end
  it "cuts flat-key art out to RGBA, finding the key from the border, and trims to the subject" do
    art = character(file("art.png")) # 320×180, red block 64×108 on #00B140
    result = py.chroma_key(art, file("cut.png"))
    expect(result["key"]).to eq("00b140")
    expect(result["coverage"]).to be_within(0.02).of(64 * 108 / (320.0 * 180))
    px = pixels(file("cut.png"))
    expect(px[0][3]).to eq(0)
    expect(px[90 * 320 + 160]).to eq([0xe0, 0x20, 0x40, 255])
    trimmed = py.chroma_key(art, file("cut-trim.png"), key: "#00B140", trim: true)
    expect(trimmed["width"]).to be_within(4).of(65)
    expect(trimmed["height"]).to be_within(4).of(109)
  end
  it "reports the cold clip of a rendered timeline" do
    colors = %w[806446 806446 506482 806446 806446]
    inputs = colors.flat_map { |c| ["-f", "lavfi", "-i", "color=0x#{c}:s=320x180:r=24:d=1"] }
    ff.run("ffmpeg", "-y", "-v", "error", *inputs, "-filter_complex", "#{(0...colors.size).map { |i| "[#{i}:v]" }.join}concat=n=#{colors.size}:v=1:a=0", "-pix_fmt", "yuv420p", file("timeline.mp4"))
    json(file("edl.json"), { fps: 24, clips: colors.each_index.map { |i| { source: "clip#{i}.mov", in: 10, out: 11, at: i } } })
    report = Media::Edit.new.tone(file("edl.json"), file("timeline.mp4"))
    expect(report[:flagged].map { |c| [c[:at], c[:flag]] }).to eq([[2.0, "cold"]])
    expect(report[:clips].first[:rgb][0]).to be_within(6).of(0x80)
    expect(report[:clips][2][:warmth_delta]).to be < -80
  end
end

RSpec.describe "Face detection through medit", :swift do
  it "returns no faces for a frame without people and writes the detections and crops of the task" do
    frame = character(file("noface.png"), width: 640, height: 360)
    edit = Media::Edit.new
    expect(edit.faces([frame], tiles: 2)).to eq(frame => [])
    out, err, status = cli("edit:faces[#{file("faces.json")},#{frame}]", env: { "CROPS" => file("crops") })
    expect(status.exitstatus).to eq(0), err
    expect(JSON.parse(out)).to include("faces" => { frame => 0 }, "crops" => [])
    expect(JSON.parse(File.read(file("faces.json")))).to eq(frame => [])
    clip = video(seconds: 2)
    expect(edit.face_track(clip, file("none.track.json"))).to include(faces: [], at: 0.0)
    expect { edit.face_track(clip, file("none.track.json"), seed: "0.5,0.5") }.to raise_error(Media::CommandError, /No face followed/)
  end
end
