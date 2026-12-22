/// One spoken sentence as its sound comes in (16 kHz mono): when to read it, and when it is over.
///
/// It is over when the voice detector hears quiet, or when its words have stood still for a second: with
/// other people talking nearby the detector never hears quiet (0 of 60 in the measurements).
struct VoiceSentence: Sendable {
    static let rate = 16_000
    /// The recognizer refuses less.
    static let shortest = rate * 3 / 10
    /// Between two readings of a sentence still being said.
    static let step = rate * 32 / 100
    /// Words that stand still this long are the whole sentence.
    static let still = rate
    /// Kept from before the voice was noticed, so the first word is whole.
    static let before = rate / 2
    /// The recognizer reads at most 15 s at once.
    static let longest = rate * 14

    private(set) var sound: [Float] = []
    private(set) var words = ""
    private var isSpeaking = false
    private var hasStopped = false
    private var readAt = 0
    private var changedAt = 0

    mutating func add(_ samples: [Float]) {
        sound += samples
        if !isSpeaking, !hasStopped, sound.count > Self.before { sound.removeFirst(sound.count - Self.before) }
    }

    mutating func voiceStarted() {
        guard !isSpeaking else { return }
        isSpeaking = true
        hasStopped = false
        readAt = sound.count
        changedAt = sound.count
    }

    mutating func voiceStopped() {
        guard isSpeaking else { return }
        isSpeaking = false
        hasStopped = true
    }

    /// The sound since the last reading is worth another, or the sentence just ended.
    var wantsReading: Bool { hasStopped || (isSpeaking && (sound.count - readAt >= Self.step || sound.count >= Self.longest)) }

    /// What the whole sound so far says.
    mutating func read(_ text: String) {
        readAt = sound.count
        if text != words {
            words = text
            changedAt = sound.count
        }
    }

    var isOver: Bool {
        hasStopped || sound.count >= Self.longest || (isSpeaking && !words.isEmpty && readAt - changedAt >= Self.still)
    }
}
