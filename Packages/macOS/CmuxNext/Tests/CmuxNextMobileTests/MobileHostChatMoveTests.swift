import Foundation
import Testing
@testable import CmuxNextMobile

/// A phone's Move to Cloud / Bring Back Local (hostd's `need_chat_move`, `control.rs`) and the app's one answer.
struct MobileHostChatMoveTests {
    @Test func aChatMoveRequestCarriesItsSessionAndDirection() {
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","request":4,"session":"0198-a","to":"cloud","phone_device_id":"p"}"#)
            == .needChatMove(request: 4, session: "0198-a", toCloud: true))
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","request":5,"session":"0198-a","to":"local","phone_device_id":"p"}"#)
            == .needChatMove(request: 5, session: "0198-a", toCloud: false))
    }

    @Test func aMalformedChatMoveIsIgnored() {
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","request":4,"session":"s","to":"mac"}"#) == nil)
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","request":4,"session":"s"}"#) == nil)
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","request":4,"to":"cloud"}"#) == nil)
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","request":4,"session":"","to":"cloud"}"#) == nil)
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","session":"s","to":"cloud"}"#) == nil)
        #expect(MobileHostEvent(line: #"{"type":"need_chat_move","request":-1,"session":"s","to":"cloud"}"#) == nil)
    }

    @Test func theAnswerSaysStartedOrWhyNot() throws {
        let started = MobileHostLaunch.chatMoveLine(request: 7, refusal: nil)
        #expect(started.last == 0x0a)
        let yes = try #require(JSONSerialization.jsonObject(with: started) as? [String: Any])
        #expect(yes["type"] as? String == "chat_move")
        #expect(yes["request"] as? Int == 7)
        #expect(yes["started"] as? Bool == true)
        #expect(yes["reason"] == nil)
        let no = try #require(JSONSerialization.jsonObject(with: MobileHostLaunch.chatMoveLine(request: 8, refusal: "This chat is already moving.")) as? [String: Any])
        #expect(no["started"] as? Bool == false)
        #expect(no["reason"] as? String == "This chat is already moving.")
    }
}
