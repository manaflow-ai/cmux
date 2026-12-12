@testable import CmuxNextSettings
import Testing

/// `agentPane.dictationSource`: what the composer's mic dictates with (`cmux` or `macos`).
/// Legacy third-party app values alias cleanly to `cmux`, and `agentPane.dictationShortcut` is retired.
struct AgentPaneDictationSourceSettingTests {
    @Test func cmuxByDefaultAndOnThePage() {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.agentPaneComposer.dictationSource == .cmux)
        #expect(snapshot.agentPaneComposer.pageValue.value(at: ["dictationSource"])?.stringValue == "cmux")
        #expect(snapshot.agentPaneComposer.pageValue.value(at: ["dictationShortcut"]) == nil)
        let row = SettingsSchema.descriptor(for: AgentPaneComposerSetting.dictationSourcePath)
        #expect(row?.defaultValue == .string("cmux"))
        #expect(row?.isPaletteExposed == true)
        #expect(SettingsSchema.agentSettableKeys.contains("agentPane.dictationSource"))
        #expect(SettingsSchema.descriptor(for: ["agentPane", "dictationShortcut"]) == nil)
        #expect(SettingsSchema.retiredKeys.contains { $0.key == "agentPane.dictationShortcut" })
    }

    @Test func eachSourceRoundTrips() {
        #expect(AgentPaneDictationSource.allCases == [.cmux, .macos])
        for source in AgentPaneDictationSource.allCases {
            let root = JSONValue.object(["agentPane": .object(["dictationSource": .string(source.rawValue)])])
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            #expect(snapshot.agentPaneComposer.dictationSource == source)
            #expect(snapshot.agentPaneComposer.pageValue.value(at: ["dictationSource"])?.stringValue == source.rawValue)
            #expect(!snapshot.diagnostics.contains { $0.path == "agentPane.dictationSource" })
        }
    }

    @Test(arguments: ["chatgpt", "claude", "gemini", "wisprFlow", "superwhisper"])
    func legacyThirdPartySourcesFallBackToCmuxWithoutDiagnostic(_ legacy: String) {
        let root = JSONValue.object(["agentPane": .object(["dictationSource": .string(legacy)])])
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(snapshot.agentPaneComposer.dictationSource == .cmux)
        #expect(!snapshot.diagnostics.contains { $0.path == "agentPane.dictationSource" })
    }

    @Test func aBadSourceIsCmuxWithADiagnostic() {
        for bad: JSONValue in [.string("ChatGPT"), .string("wispr"), .bool(true), .number(1)] {
            let root = JSONValue.object(["agentPane": .object(["dictationSource": bad, "showDictation": .bool(false)])])
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            #expect(snapshot.agentPaneComposer.dictationSource == .cmux)
            #expect(snapshot.agentPaneComposer.showDictation == false)
            #expect(snapshot.diagnostics.contains { $0.path == "agentPane.dictationSource" })
        }
    }

    @Test func sitsAfterShowDictationOnTheSettingsPage() {
        // The Message Box card sits on Settings > Chat (settings overhaul, 2026-11-07).
        let keys = SettingsPageLayout.specs.first { $0.id == "chat" }?.groups.flatMap(\.keys) ?? []
        let show = keys.firstIndex(of: "agentPane.showDictation")
        #expect(show != nil && keys.firstIndex(of: "agentPane.dictationSource") == show.map { $0 + 1 })
        #expect(!keys.contains("agentPane.dictationShortcut"))
    }
}
