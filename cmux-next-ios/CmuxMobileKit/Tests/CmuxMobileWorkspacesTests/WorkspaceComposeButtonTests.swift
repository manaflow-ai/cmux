#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-07: the task composer and the top-right New Workspace button are gone; the + at the
/// bottom right is the workspace compose button, which morphs into a panel of the ways to start, as
/// Slack's does. These fail if either old entry point comes back or the button leaves the list.
@Suite struct WorkspaceComposeButtonTests {
    static var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    static func source(_ path: String) throws -> String {
        try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
    }

    @Test func theTaskComposerAndItsButtonAreGone() {
        for retired in ["CmuxMobileWorkspaces/TaskComposerScreen.swift", "CmuxMobileWorkspaces/TaskComposerSheets.swift",
                        "CmuxMobileWorkspaces/NewTaskFloatingButton.swift"] {
            #expect(!FileManager.default.fileExists(atPath: Self.sources.appendingPathComponent(retired).path), "\(retired)")
        }
    }

    @Test func noScreenPlacesTheNewTaskButton() throws {
        for file in ["CmuxMobileShell/Screens.swift", "CmuxMobileShell/ShellTabs.swift"] {
            #expect(!(try Self.source(file)).contains("newTaskButton("), "\(file)")
        }
    }

    /// The top bar keeps only the filter and view options; New Workspace is the compose button over
    /// the list, which leaves its room under the last row.
    @Test func newWorkspaceIsTheComposeButtonNotAToolbarItem() throws {
        let list = try Self.source("CmuxMobileWorkspaces/WorkspacesList.swift")
        #expect(!list.contains("NewWorkspaceButton("))
        #expect(!list.contains("Label(\"New Workspace\", systemImage: \"square.and.pencil\")"))
        #expect(list.contains(".overlay { WorkspaceComposeHost(host: self) }"))
        #expect(list.contains(".environment(\\.cmuxMobileFloatingBottomRoom, WorkspaceComposeButton.room)"))
    }

    /// With no Mac to create on it shows dimmed, takes the tap and says why, and an open panel
    /// closes. Never `.disabled`: a disabled button takes no touch, so the tap went through to the
    /// workspace row under it (Aziz, 2026-12-09: "clicks go to the workspace row underneath it").
    @Test func withNoTargetMacItIsDimmedAndSaysWhy() throws {
        let button = try Self.source("CmuxMobileWorkspaces/WorkspaceComposeButton.swift")
        #expect(!button.contains(".disabled(target == nil)"))
        #expect(button.contains(".opacity(target == nil ? 0.45 : 1)"))
        #expect(button.contains("guard target != nil else { return unavailable() }"))
        #expect(button.contains(".onChange(of: target == nil) { _, gone in if gone { setOpen(false) } }"))
    }

    /// Slack's geometry: a 56 pt circle 12 pt above the tab bar; the open panel's corners are
    /// concentric with its primary pill's.
    @Test func geometryMatchesSlacks() {
        #expect(WorkspaceComposeButton.size == 56)
        #expect(WorkspaceComposeButton.room == WorkspaceComposeButton.size + WorkspaceComposeButton.gap)
        #expect(WorkspaceComposeButton.panelRadius == WorkspaceComposeButton.pillHeight / 2 + WorkspaceComposeButton.pillInset)
        #expect(WorkspaceComposeButton.size >= 44)
        #expect(WorkspaceComposeButton.pillHeight >= 44)
    }

    /// Aziz, 2026-12-09: the + was larger than Slack's, and New Workspace came in differently from
    /// Slack's Message. The pill's icon and words are one centered group laid out at full size under the
    /// pill's clip, the closed circle's icon cross-fading into the pill's in place (no symbol replace
    /// effect, no words inserted mid-morph). Aziz, 2026-12-21: closed, the + is the system's compose icon.
    @Test func thePillComesInAsSlacksDoes() throws {
        let button = try Self.source("CmuxMobileWorkspaces/WorkspaceComposeButton.swift")
        #expect(button.contains("static let closedFont = Font.system(size: 20, weight: .medium)"))
        #expect(!button.contains("Image(systemName: \"plus\")"), "the closed button is a compose icon, not a +")
        #expect(button.components(separatedBy: "Image(systemName: \"square.and.pencil\")").count == 3,
                "the same icon closed and open")
        #expect(!button.contains(".contentTransition(.symbolEffect(.replace"))
        #expect(!button.contains("if open {\n                    Text(\"New Workspace\")"))
        #expect(button.contains(".offset(x: open ? 0 : (wordsWidth + Self.spacing) / 2)"))
        #expect(button.contains(".clipShape(.capsule)"))
        // The label carries no animation of its own: its fades are states changed in their own
        // transactions, so the icon and the words only ever move with the morph's spring.
        let start = try #require(button.range(of: "struct ComposePillLabel: View {"))
        let end = try #require(button.range(of: "struct ComposeFades", range: start.upperBound..<button.endIndex))
        #expect(!button[start.upperBound..<end.lowerBound].contains(".animation("))
        #expect(ComposePillLabel.hidden > 0, "a view at opacity 0 leaves the render tree and joins the morph late")
    }

    /// Aziz, 2026-12-10: with Open Recent open the panel filled the list up to the top bar, so no tap
    /// could close it. It stops short of the top by a quarter of the room, at least 120 pt, on every
    /// height (a small phone, a large one, the Duo's inner screen, a short landscape room).
    @Test func theOpenPanelLeavesRoomToTapOut() {
        for height: CGFloat in [400, 560, 640, 700, 760, 1100] {
            let panel = WorkspaceComposeButton.maxPanelHeight(in: height)
            let above = height - WorkspaceComposeButton.gap - panel
            #expect(above >= WorkspaceComposeButton.tapOutMin, "\(height): \(above) pt above the panel")
            #expect(above >= height * WorkspaceComposeButton.tapOutShare - 0.5, "\(height)")
        }
        // A room too short for both still shows the circle.
        #expect(WorkspaceComposeButton.maxPanelHeight(in: 100) == WorkspaceComposeButton.size)
    }

    /// Past its tallest the panel scrolls with no indicator ("ideally no scroll knob"), and a row
    /// opened in place scrolls up to show its choices.
    @Test func thePanelScrollsWithNoKnob() throws {
        let button = try Self.source("CmuxMobileWorkspaces/WorkspaceComposeButton.swift")
        #expect(button.contains(".scrollIndicators(.hidden)"))
        #expect(button.contains("reader.scrollTo(section, anchor: .top)"))
        for section in ["agentChat", "agentWorkspace", "recent", "mac"] {
            #expect(button.contains(".id(ComposeSection.\(section))"), "\(section)")
        }
    }

    /// Open Folder… is Browse Folders…'s Go to Folder…, not a row of its own; the row stays only where
    /// the Mac's folders can't be browsed, so a typed path is never out of reach.
    @Test func openFolderLivesInBrowseFolders() throws {
        let button = try Self.source("CmuxMobileWorkspaces/WorkspaceComposeButton.swift")
        #expect(button.contains("if options.directories, !browsesFolders {"))
        let browser = try Self.source("CmuxMobileWorkspaces/MacFolderBrowser.swift")
        #expect(browser.contains("Button(\"Go to Folder…\""))
        #expect(browser.contains(".accessibilityIdentifier(\"folders.goTo\")"))
        #expect(browser.contains("path.append(folder.path)"))
    }

    @Test func namesFoldersAndAgentsAsTheMenuDid() {
        #expect(WorkspaceComposeButton.folderName("~") == "Home")
        #expect(WorkspaceComposeButton.folderName("/Users/a/code/cmux") == "cmux")
        #expect(WorkspaceComposeButton.agentName("claude") == "Claude")
        #expect(WorkspaceComposeButton.agentName("gemini") == "Gemini")
    }
}
#endif
