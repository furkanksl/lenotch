/// Detects the end of a recording after confirmed speech and a continuous run of quiet audio.
struct AssistantPauseDetector {
    private let requiredQuietSamples: Int
    private var hasHeardSpeech = false
    private var quietSamples = 0

    init(duration: Double, sampleRate: Int) {
        requiredQuietSamples = Int((duration * Double(sampleRate)).rounded(.up))
    }

    var hasElapsed: Bool { hasHeardSpeech && quietSamples >= requiredQuietSamples }

    mutating func observe(probability: Float, sampleCount: Int) {
        if probability >= 0.5 { hasHeardSpeech = true }
        // Ambiguous frames are not enough to confirm speech, but shouldn't count as silence.
        if hasHeardSpeech, probability < 0.35 {
            quietSamples += sampleCount
        } else {
            quietSamples = 0
        }
    }
}
