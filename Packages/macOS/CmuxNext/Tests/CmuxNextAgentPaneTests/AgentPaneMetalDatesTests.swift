import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The Metal side's timestamp lines over turns ("Yesterday 5:04 PM"), as React's `timestamps.ts` decides them, drawn
/// as chrome: never in the prompt's text, so copy and VoiceOver skip them as React's do (verify 9fd0e4ac).
@Suite("Metal transcript date lines")
struct AgentPaneMetalDatesTests {
    static let hour = AgentPaneMetalDates.hour

    @Test func aLineShowsAsReactDecidesIt() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowMs = now.timeIntervalSince1970 * 1000
        // The chat's first prompt, read from the start, over an hour old.
        #expect(AgentPaneMetalDates.line(promptAt: nowMs - 2 * Self.hour, first: true, fromStart: true, previousAnswerAt: nil, now: now) != nil)
        #expect(AgentPaneMetalDates.line(promptAt: nowMs - 2 * Self.hour, first: true, fromStart: false, previousAnswerAt: nil, now: now) == nil)
        #expect(AgentPaneMetalDates.line(promptAt: nowMs - Self.hour / 2, first: true, fromStart: true, previousAnswerAt: nil, now: now) == nil)
        // A later prompt: over an hour after the previous turn's answer; none after a turn with no answer.
        let at = nowMs - 3 * Self.hour
        #expect(AgentPaneMetalDates.line(promptAt: at, first: false, fromStart: true, previousAnswerAt: at - 2 * Self.hour, now: now) != nil)
        #expect(AgentPaneMetalDates.line(promptAt: at, first: false, fromStart: true, previousAnswerAt: at - Self.hour / 2, now: now) == nil)
        #expect(AgentPaneMetalDates.line(promptAt: at, first: false, fromStart: true, previousAnswerAt: nil, now: now) == nil)
    }

    @Test func theWordsFollowTheDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US")
        let now = Date(timeIntervalSince1970: 1_800_000_000) // Fri, Jan 15, 2027, 08:00 UTC
        let words = AgentPaneMetalDates.dayWords(locale)
        let text = { (ago: Double) in
            AgentPaneMetalDates.text(now.addingTimeInterval(-ago), now: now, words: words, calendar: calendar, locale: locale)
        }
        #expect(text(3600).hasPrefix("Today "))
        #expect(text(86_400).hasPrefix("Yesterday "))
        #expect(text(3 * 86_400).hasPrefix("Tuesday "))
        #expect(text(30 * 86_400).hasPrefix("Wed, Dec 16"))
    }

    /// The records give the first prompt its line in its title; the presenter draws it as glyphs, not text.
    @Test func thePromptCarriesItsLineAsChrome() throws {
        let old = Date().timeIntervalSince1970 * 1000 - 5 * Self.hour
        var records = AgentPaneMetalRecords()
        _ = records.take(["seq": 1, "dir": "mux", "kind": "created", "msg": [String: Any]()])
        _ = records.take(["seq": 2, "dir": "mux", "kind": "user_message", "at": old, "msg": ["text": "Hello"]])
        let prompt = try #require(records.items.first { $0.id == "u2" })
        #expect(prompt.title.hasPrefix(MacAgentPaneMarks.date))
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems([prompt])
        let block = document.laidBlock(0).block
        var plain = prompt
        plain.title = ""
        let bare = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        bare.setItems([plain])
        #expect(block.text == bare.laidBlock(0).block.text)
        #expect(block.glyphs.count > bare.laidBlock(0).block.glyphs.count)
    }
}
