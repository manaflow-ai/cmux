import CmuxNextSettings
import Testing

/// `agentPane.attachmentView`: how the composer and sent messages show attachments, inline by
/// default (one place for an attachment: inline in the text where it was added, as Messages does).
/// It reaches the page on the `composer` event (webviews composerSettings.ts).
struct AgentPaneAttachmentViewSettingTests {
    @Test func inlineByDefaultAndOnThePage() {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.agentPaneComposer.attachmentView == .inline)
        #expect(snapshot.agentPaneComposer.pageValue.value(at: ["attachmentView"])?.stringValue == "inline")
        let row = SettingsSchema.descriptor(for: AgentPaneComposerSetting.attachmentViewPath)
        #expect(row?.defaultValue == .string("inline"))
        #expect(row?.section == .general)
    }

    @Test func eachChoiceRoundTrips() {
        for view in [AgentPaneAttachmentView.strip, .inline, .strip, .inline] {
            let root = JSONValue.object(["agentPane": .object(["attachmentView": .string(view.rawValue)])])
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            #expect(snapshot.agentPaneComposer.attachmentView == view)
            #expect(snapshot.agentPaneComposer.pageValue.value(at: ["attachmentView"])?.stringValue == view.rawValue)
            #expect(snapshot.agentPaneComposer.showDictation == true)
            #expect(!snapshot.diagnostics.contains { $0.path == "agentPane.attachmentView" })
        }
    }

    @Test func legacyBothNormalizesToInlineWithoutDiagnostic() {
        let root = JSONValue.object(["agentPane": .object(["attachmentView": .string("both"), "spellChecking": .bool(true)])])
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(snapshot.agentPaneComposer.attachmentView == .inline)
        #expect(snapshot.agentPaneComposer.pageValue.value(at: ["attachmentView"])?.stringValue == "inline")
        #expect(snapshot.agentPaneComposer.spellChecking == true)
        #expect(!snapshot.diagnostics.contains { $0.path == "agentPane.attachmentView" })
    }

    @Test func aBadValueIsInlineWithADiagnostic() {
        for bad: JSONValue in [.string("row"), .string("Strip"), .bool(true), .number(1)] {
            let root = JSONValue.object(["agentPane": .object(["attachmentView": bad, "spellChecking": .bool(true)])])
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            #expect(snapshot.agentPaneComposer.attachmentView == .inline)
            #expect(snapshot.agentPaneComposer.spellChecking == true)
            #expect(snapshot.diagnostics.contains { $0.path == "agentPane.attachmentView" })
        }
    }
}
