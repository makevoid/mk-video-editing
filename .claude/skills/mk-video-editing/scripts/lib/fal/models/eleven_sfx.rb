require_relative "base"

module Fal
  module Models
    # https://fal.ai/models/elevenlabs/sound-effects/v3: sound effects from a text description (paid, explicit request only).
    # text ≤ 450 characters; duration_seconds 0.5..30 (nil: the model picks); prompt_influence 0..1 (higher = more literal).
    class ElevenSfx < Base
      ENDPOINT = "elevenlabs/sound-effects/v3".freeze
      DEFAULTS = { output_format: "mp3_44100_192", prompt_influence: 0.4 }.freeze

      def generate(text:, duration: nil, **opts)
        call(text: text, duration_seconds: duration, **opts)
      end
    end
  end
end
