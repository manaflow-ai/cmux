import Foundation
import Testing
@testable import CmuxRemoteLayerWire

/// The accessibility tree's later fields are optional both ways: an older cmux refuses a whole tree whose `actions`
/// names a verb it does not know, and an older helper sends neither identifiers nor stable ids.
@Suite("The accessibility tree reads across versions")
struct RemoteLayerAccessibilityWireTests {
    typealias M = RemoteLayerMessage

    private func object(_ message: M) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: RemoteLayerFraming.encode(message)) as? [String: Any])
    }

    @Test("a later verb goes beside actions, never in it")
    func laterVerbs() throws {
        let node = M.AccessibilityNode(id: 1, parent: -1, role: "AXTextField", x: 0, y: 0, width: 1, height: 1,
                                       actions: [.press, .setValue, .focus, .showMenu, .scrollToVisible], identifier: "name")
        let sent = try #require((try object(.accessibilityTree(.init(nodes: [node], stableIDs: true)))["nodes"] as? [[String: Any]])?.first)
        #expect(sent["actions"] as? [String] == ["press", "focus"])
        #expect(sent["moreActions"] as? [String] == ["setValue", "showMenu", "scrollToVisible"])
        #expect(sent["identifier"] as? String == "name")
        for verb in [M.AccessibilityVerb.press, .focus, .setValue, .showMenu, .scrollToVisible] { #expect(node.takes(verb)) }
        #expect(!node.takes(.increment))
        let plain = M.AccessibilityNode(id: 1, parent: -1, role: "AXGroup", x: 0, y: 0, width: 1, height: 1)
        let bare = try #require((try object(.accessibilityTree(.init(nodes: [plain])))["nodes"] as? [[String: Any]])?.first)
        #expect(bare["moreActions"] == nil && bare["identifier"] == nil)
        #expect(try object(.accessibilityAction(.init(seq: 1, id: 2, verb: .press)))["value"] == nil)
    }

    @Test("an older helper's tree reads, and a verb this side does not know is skipped")
    func otherVersions() throws {
        var framing = RemoteLayerFraming()
        let old = #"{"t":"axTree","nodes":[{"id":0,"parent":-1,"role":"AXButton","subrole":"","label":"OK","value":"","help":"","x":0,"y":0,"width":1,"height":1,"enabled":true,"focused":false,"actions":["press"]}]}"#
        guard case .accessibilityTree(let tree)? = try framing.feed(Data(old.utf8 + [0x0A])).first else { Issue.record("no tree"); return }
        #expect(tree.stableIDs == nil && tree.nodes[0].identifier == nil && tree.nodes[0].takes(.press))
        let later = old.replacingOccurrences(of: #""actions":["press"]"#, with: #""actions":["press"],"moreActions":["fly","showMenu"]"#)
        guard case .accessibilityTree(let newer)? = try framing.feed(Data(later.utf8 + [0x0A])).first else { Issue.record("no tree"); return }
        #expect(newer.nodes[0].takes(.showMenu) && newer.nodes[0].takes(.press) && !newer.nodes[0].takes(.setValue))
    }
}
