import Testing
@testable import CmuxMobileVoice

/// When a spoken sentence is read and when it is over.
struct VoiceSentenceTests {
    private func seconds(_ time: Double) -> [Float] { Array(repeating: 0.1, count: Int(time * Double(VoiceSentence.rate))) }

    @Test func quietIsNeverRead() {
        var sentence = VoiceSentence()
        for _ in 0..<40 { sentence.add(seconds(0.1)) }
        #expect(!sentence.wantsReading && !sentence.isOver)
        #expect(sentence.sound.count == VoiceSentence.before, "only the moment before a voice is kept")
    }

    @Test func aVoiceIsReadAsItGrowsAndEndsAtThePause() {
        var sentence = VoiceSentence()
        sentence.add(seconds(1))
        sentence.voiceStarted()
        sentence.add(seconds(0.2))
        #expect(!sentence.wantsReading)
        sentence.add(seconds(0.2))
        #expect(sentence.wantsReading)
        sentence.read("open")
        #expect(!sentence.wantsReading && !sentence.isOver)
        sentence.add(seconds(0.1))
        sentence.voiceStopped()
        #expect(sentence.wantsReading && sentence.isOver)
    }

    /// People talking nearby: the detector never hears quiet, the words standing still end it.
    @Test func wordsThatStandStillEndIt() {
        var sentence = VoiceSentence()
        sentence.voiceStarted()
        for words in ["open", "open cmux", "open cmux", "open cmux"] {
            sentence.add(seconds(0.4))
            sentence.read(words)
            #expect(!sentence.isOver)
        }
        sentence.add(seconds(0.4))
        sentence.read("open cmux")
        #expect(sentence.isOver)
    }

    @Test func aVoiceWithNoWordsYetGoesOn() {
        var sentence = VoiceSentence()
        sentence.voiceStarted()
        for _ in 0..<10 {
            sentence.add(seconds(0.4))
            sentence.read("")
        }
        #expect(!sentence.isOver)
    }

    @Test func aSentenceWithoutEndIsCutWhereTheRecognizerStops() {
        var sentence = VoiceSentence()
        sentence.voiceStarted()
        sentence.add(seconds(14))
        #expect(sentence.wantsReading && sentence.isOver)
    }
}
