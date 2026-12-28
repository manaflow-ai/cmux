import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextPages

@MainActor
@Suite struct ChromiumQuestionKeyParsedReplyTests {
    @Test func parseReplyPreservesOptionAnswersAndOptionalAnnotations() throws {
        let withoutAnnotations = try #require(ChromiumQuestionKeyChannel.parseReply(
            #"{"optionId":"allow","answers":{"Question":"My answer","Count":2,"Confirmed":true}}"#
        ))
        #expect(withoutAnnotations.optionID == "allow")
        #expect(withoutAnnotations.answers == [
            "Question": .string("My answer"),
            "Count": .number(2),
            "Confirmed": .bool(true),
        ])
        #expect(withoutAnnotations.annotations == nil)

        let withAnnotations = try #require(ChromiumQuestionKeyChannel.parseReply(
            #"{"optionId":"other","answers":{"Question":"Custom"},"annotations":{"note":"extra"}}"#
        ))
        #expect(withAnnotations.optionID == "other")
        #expect(withAnnotations.answers == ["Question": .string("Custom")])
        #expect(withAnnotations.annotations == ["note": .string("extra")])
    }

    @Test func parseReplyRejectsInvalidEnvelopes() {
        #expect(ChromiumQuestionKeyChannel.parseReply(#"{"optionId":"","answers":{}}"#) == nil)
        #expect(ChromiumQuestionKeyChannel.parseReply(#"{"optionId":"allow","answers":[]}"#) == nil)
        #expect(ChromiumQuestionKeyChannel.parseReply(#"{"optionId":"allow","answers":{},"annotations":[]}"#) == nil)
        #expect(ChromiumQuestionKeyChannel.parseReply(#"{"optionId":"allow","answers":{},"extra":1}"#) == nil)
        #expect(ChromiumQuestionKeyChannel.parseReply("not json") == nil)
    }
}
