import AppKit
import CmuxNextDesign
import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The sidebar's workspace group editor is native AppKit (`GroupEditorService` +
/// `SidebarGroupEditorContentView`) in one reusable glass panel. It opens synchronously in a single
/// step with no fade or grow in, commits a typed name when closed, and preserves external renames
/// when the field is untouched.
@MainActor @Suite(.serialized, .closesItsWindows) struct GroupEditorServiceTests {
    final class Record {
        var renames: [String] = []
        var colors: [GroupColor] = []
        var items: [String] = []
        var closes = 0
    }

    static func events(_ record: Record) -> SidebarGroupEditorEvents {
        SidebarGroupEditorEvents(rename: { record.renames.append($0) }, color: { record.colors.append($0) }, customColor: {},
                                 item: { record.items.append($0) }, close: { record.closes += 1 })
    }

    static let group = SidebarGroup(id: GroupID("g-work"), name: "Work", color: .blue, workspaces: [])
    static let items = [[SidebarGroupEditorItem(id: "workspaceGroup.newWorkspace", title: "New Workspace in Group", icon: .workspaceNew)], []]

    @Test func aTypedNameCommitsWhenTheEditorCloses() throws {
        let service = GroupEditorService()
        let record = Record()
        let parent = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.closeAfterTest() }
        service.present(Self.group, items: Self.items, anchor: PopupAnchor(rect: CGRect(x: 240, y: 650, width: 100, height: 30), edge: .leading),
                        parent: parent, themeAnchor: parent.contentView ?? NSView(), ordersFront: false, events: Self.events(record))
        let content = try #require(service.contentView)
        #expect(content.nameField.stringValue == "Work")
        service.recordDraft("  Docs  ")
        service.pickColor(.red)
        service.dismiss()
        #expect(record.colors == [.red])
        #expect(record.renames == ["Docs"])
        #expect(record.closes == 1)
        service.dismiss()
        #expect(record.closes == 1, "a second close reports nothing")
    }

    /// A name changed elsewhere while the field is untouched is not written back on close.
    @Test func anUntouchedFieldLeavesANameChangedElsewhere() throws {
        let service = GroupEditorService()
        let record = Record()
        let parent = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.closeAfterTest() }
        service.present(Self.group, items: Self.items, anchor: PopupAnchor(rect: CGRect(x: 240, y: 650, width: 100, height: 30), edge: .leading),
                        parent: parent, themeAnchor: parent.contentView ?? NSView(), ordersFront: false, events: Self.events(record))
        var renamed = Self.group
        renamed.name = "Office"
        service.refresh(renamed)
        #expect(service.contentView?.nameField.stringValue == "Office")
        service.dismiss()
        #expect(record.renames.isEmpty, "closing an untouched editor renamed the group back")
    }

    /// A refresh preserves the user's in-progress draft.
    @Test func refreshKeepsTypedDraftAndRunningAnItemCommitsItFirst() throws {
        let service = GroupEditorService()
        let record = Record()
        let parent = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.closeAfterTest() }
        service.present(Self.group, items: Self.items, anchor: PopupAnchor(rect: CGRect(x: 240, y: 650, width: 100, height: 30), edge: .leading),
                        parent: parent, themeAnchor: parent.contentView ?? NSView(), ordersFront: false, events: Self.events(record))
        service.recordDraft("Docs")
        var renamed = Self.group
        renamed.name = "Office"
        service.refresh(renamed)
        #expect(service.open?.draft == "Docs")
        service.runItem("workspaceGroup.newWorkspace")
        #expect(record.renames == ["Docs"])
        #expect(record.items == ["workspaceGroup.newWorkspace"])
        #expect(record.closes == 1)
    }

    @Test func theCardShowsSynchronouslyInOneStepWithoutFadingIn() async throws {
        try #require(await GUIAnimationTestSupport.animatesHere(), "requires an awake fleet display; a skip is not regression evidence")
        let service = GroupEditorService()
        let record = Record()
        let parent = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFrontRegardless()
        defer { parent.closeAfterTest() }
        let anchor = PopupAnchor(rect: CGRect(x: 240, y: 650, width: 100, height: 30), edge: .leading)
        service.present(Self.group, items: Self.items, anchor: anchor, parent: parent, themeAnchor: parent.contentView ?? NSView(),
                        ordersFront: true, events: Self.events(record))
        let panel = try #require(service.panel)
        defer { panel.closeAfterTest() }
        #expect(service.isCardShown, "native editor shows immediately in one step")
        #expect(!panel.ignoresMouseEvents)
        let layer = try #require(panel.contentView?.layer)
        #expect(layer.animation(forKey: "opacity") == nil, "opening must not fade in")
        #expect(layer.animation(forKey: "sublayerTransform") == nil, "opening must not grow in")
        service.dismiss()
        #expect(record.closes == 1)
    }

    @Test func theCardMatchesItsScaleAtEveryDensity() {
        let design = DesignSettings.shared
        let saved = (design.densityTokens, design.overrides[.chromeFontSize])
        defer {
            design.densityTokens = saved.0
            design.setOverride(.chromeFontSize, saved.1)
        }
        design.setOverride(.chromeFontSize, nil)
        for density in design.availableDensities {
            design.densityTokens = density
            let standard = 240 * Typography.pageScale
            #expect(abs(SidebarGroupEditor.width - standard) <= 0.5)
            #expect(SidebarGroupEditor.width >= 239.5)
        }
        design.densityTokens = DensityPreset.spacious.tokens
        #expect(SidebarGroupEditor.width > 250)
    }

    @Test func theCardFollowsTheTextSize() {
        let design = DesignSettings.shared
        let saved = (design.densityTokens, design.overrides[.chromeFontSize])
        defer {
            design.densityTokens = saved.0
            design.setOverride(.chromeFontSize, saved.1)
        }
        design.densityTokens = DensityPreset.compact.tokens
        design.setOverride(.chromeFontSize, 11)
        #expect(abs(SidebarGroupEditor.width - 240) <= 0.5)
        design.setOverride(.chromeFontSize, 16)
        #expect(Typography.pageScale > 1)
        #expect(abs(SidebarGroupEditor.width - 240 * Typography.pageScale) <= 0.5)
    }

    @Test func aVeiledCardCastsNoShadow() {
        let panel = GroupEditorPanel(content: NSView(), width: SidebarGroupEditor.width)
        defer { panel.closeAfterTest() }
        panel.veil()
        #expect(!panel.castsShadow, "the closed editor's shadow stayed over the window")
    }

    @Test func theEditorDrawsInTheSidebarsTheme() throws {
        let service = GroupEditorService()
        let parent = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.closeAfterTest() }
        let anchor = PopupAnchor(rect: CGRect(x: 240, y: 650, width: 100, height: 30), edge: .leading)
        for _ in 0 ..< 2 {
            let sidebar = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 600))
            let scope = ThemeScope(level: .room)
            scope.root(sidebar)
            service.present(Self.group, items: Self.items, anchor: anchor, parent: parent, themeAnchor: sidebar,
                            ordersFront: false, events: Self.events(Record()))
            let panel = try #require(service.panel)
            #expect(panel.themeScope === scope.fullStrength, "the editor drew outside the sidebar's theme")
            service.dismiss()
        }
    }
}
