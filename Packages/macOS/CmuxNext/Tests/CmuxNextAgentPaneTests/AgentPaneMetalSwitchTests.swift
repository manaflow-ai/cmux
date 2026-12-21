@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The prototype's own DEBUG build, tagged `metal-transcript`, opens its agent chats split with no launch environment
/// (Aziz: "next time don't do that, enable the switch automatically"); `CMUX_METAL_TRANSCRIPT=0` turns it off there,
/// `=1` on anywhere; every other build is off unless asked.
@Suite("Metal transcript launch switch")
struct AgentPaneMetalSwitchTests {
    /// An app bundle as the fleet builds it: its id, the tag its `LSEnvironment` ships, its name.
    static func app(_ name: String, id: String, tag: String?, in folder: URL) throws -> Bundle {
        let contents = folder.appending(path: "\(name).app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL"]
        if let tag { info["LSEnvironment"] = ["CMUX_TAG": tag] }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))
        return try #require(Bundle(url: folder.appending(path: "\(name).app")))
    }

    @Test func theMetalTranscriptDebugBuildOpensSplitUnlessTurnedOff() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "metal-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prototype = try Self.app("cmux DEV metal-transcript", id: "com.cmuxterm.app.debug.metal.transcript",
                                     tag: "metal-transcript", in: folder)
        let other = try Self.app("cmux DEV other", id: "com.cmuxterm.app.debug.other", tag: "other", in: folder)
        let nightly = try Self.app("cmux NIGHTLY", id: "com.cmuxterm.app.nightly", tag: nil, in: folder)
        // The prototype's build: on as it opens, off when asked.
        #expect(AgentPaneMetalSwitch.isOn(environment: [:], bundle: prototype, debug: true))
        #expect(!AgentPaneMetalSwitch.isOn(environment: ["CMUX_METAL_TRANSCRIPT": "0"], bundle: prototype, debug: true))
        #expect(AgentPaneMetalSwitch.isOn(environment: ["CMUX_METAL_TRANSCRIPT": "1"], bundle: prototype, debug: true))
        // Only a DEBUG compile turns it on by itself (a bench build of the same tag does not).
        #expect(!AgentPaneMetalSwitch.isOn(environment: [:], bundle: prototype, debug: false))
        // Other builds: off unless asked, whatever tag the environment inherited from another cmux says.
        #expect(!AgentPaneMetalSwitch.isOn(environment: ["CMUX_TAG": "metal-transcript"], bundle: other, debug: true))
        #expect(AgentPaneMetalSwitch.isOn(environment: ["CMUX_METAL_TRANSCRIPT": "1"], bundle: other, debug: true))
        #expect(!AgentPaneMetalSwitch.isOn(environment: [:], bundle: nightly, debug: true))
    }
}
#endif
