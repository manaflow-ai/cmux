import Foundation
import Testing
@testable import CmuxRemoteLayerWire

/// `accessRequest`, the one message a helper sends about its access: it asks, and states nothing.
@Suite("The access request message")
struct RemoteLayerAccessRequestMessageTests {
    @Test("accessRequest round-trips and carries only its id and the level asked for")
    func roundTrips() throws {
        let request = M.AccessRequest(id: 7, access: .control)
        #expect(try roundTrip(.accessRequest(request)) == [.accessRequest(request)])
        let object = try jsonObject(.accessRequest(request))
        #expect(Set(object.keys) == ["t", "id", "access"])
        #expect(object["t"] as? String == "accessRequest")
        #expect(object["id"] as? Int == 7)
        #expect(object["access"] as? String == "control")
        #expect(RemoteLayerMessage.accessRequest(request).inputSequence == nil)
    }

    @Test("extra keys are ignored, and a cmux that does not know the message would skip it")
    func extraKeys() throws {
        var framing = RemoteLayerFraming()
        let decoded = try framing.feed(Data(#"{"t":"accessRequest","id":2,"access":"see","reason":"later"}"#.utf8 + [0x0A]))
        #expect(decoded == [.accessRequest(M.AccessRequest(id: 2, access: .see))])
    }

    @Test("no message a helper sends states a level: the level-bearing ones are cmux's, or only ask")
    func nothingAHelperSendsSetsALevel() throws {
        // Every case with an `access` key on the wire. `hello` and `access` are cmux's to send; `accessRequest` asks.
        var carrying: [String] = []
        for message in everyCase {
            let object = try jsonObject(message)
            if object["access"] != nil || object["cmux"] != nil { carrying.append(message.type) }
        }
        #expect(carrying == ["access", "accessRequest"])
    }
}
