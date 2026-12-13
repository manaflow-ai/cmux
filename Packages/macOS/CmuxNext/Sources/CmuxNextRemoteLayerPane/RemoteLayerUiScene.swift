#if DEBUG
public import AppKit
import CmuxNextDesign

/// DEBUG ONLY: the UI shell's any-content pane scenes (Prototypes/UiLayerHost `cmux-ui-agentpane --shoot DIR --scene
/// remote-layer-states,remote-layer-approval`): every state a pane shows, and every form of cmux's approval card, from
/// the module's own views, one window per state, without the app or a helper.
@MainActor
public enum RemoteLayerUiScene {
    /// Opens the scene `name`'s windows and returns what the caller keeps alive for the shot.
    public static func show(_ name: String) -> [AnyObject] {
        switch name {
        case "remote-layer-states": states()
        case "remote-layer-approval": approvals()
        default: []
        }
    }

    static let local = RemoteLayerHelperSigner(identifier: "viewer", teamID: nil, cdhash: String(repeating: "a1", count: 20),
                                               path: "/Users/you/Projects/viewer/.build/debug/viewer")
    static let developer = RemoteLayerHelperSigner(identifier: "com.example.viewer", teamID: "ABCDE12345", cdhash: String(repeating: "b2", count: 20),
                                                   path: "/Applications/Viewer.app", developer: "Example Software Inc.")

    /// Each pane state, at the size a pane in a split shows it.
    private static func states() -> [AnyObject] {
        let cases: [(String, RemoteLayerPaneSession.Phase, preview: Bool, error: String?)] = [
            ("Empty: no helper yet", .empty, false, nil),
            ("Restored: waits for the person", .paused, false, nil),
            ("Starting", .starting, false, nil),
            ("Running", .running, false, nil),
            ("Not responding", .notResponding, false, nil),
            ("Crashed", .ended(reason: "killed by signal 11 (SIGSEGV)", crashed: true), false, nil),
            ("Quit", .ended(reason: "exited 0", crashed: false), false, nil),
            ("Not added", .blocked(.notAdded(local)), false, nil),
            ("Not signed", .blocked(.notSigned("/Users/you/bin/viewer.sh is a script")), false, nil),
            ("New build in Preview", .running, true, nil),
            ("A helper's error", .running, false, "viewer: could not open data.json"),
        ]
        // The new states in a narrow pane (a three-way split) and a wide one (a pane alone in a large window).
        let sizes: [(String, RemoteLayerPaneSession.Phase, preview: Bool, NSSize)] = [
            ("Not added, narrow pane", .blocked(.notAdded(local)), false, NSSize(width: 300, height: 280)),
            ("Not signed, narrow pane", .blocked(.notSigned("/Users/you/bin/viewer.sh is a script")), false, NSSize(width: 300, height: 280)),
            ("Preview, narrow pane", .running, true, NSSize(width: 300, height: 280)),
            ("Not added, wide pane", .blocked(.notAdded(local)), false, NSSize(width: 1100, height: 640)),
            ("Preview, wide pane", .running, true, NSSize(width: 1100, height: 640)),
        ]
        let inSplit: [NSWindow] = cases.map { caption, phase, preview, error in
            pane(caption, phase, preview: preview, error: error, size: NSSize(width: 560, height: 360))
        }
        let sized: [NSWindow] = sizes.map { caption, phase, preview, size in pane(caption, phase, preview: preview, error: nil, size: size) }
        return inSplit + sized
    }

    private static func pane(_ caption: String, _ phase: RemoteLayerPaneSession.Phase, preview: Bool, error: String?, size: NSSize) -> NSWindow {
        let pane = RemoteLayerPaneView(frame: NSRect(origin: .zero, size: size))
        // A stand-in for the helper's picture where one would show.
        switch phase {
        case .running, .notResponding: pane.addSubview(StandInPicture(frame: pane.bounds), positioned: .below, relativeTo: nil)
        default: break
        }
        pane.showPhase(phase, name: "viewer")
        pane.showPreview(preview)
        if let error { pane.showError(error) }
        return window("Pane: \(caption)", pane)
    }

    /// Each form of the card: who signed the code, who asked, and a new build of an added helper.
    private static func approvals() -> [AnyObject] {
        let icon = RemoteLayerHelperLook.icon(path: "/System/Applications/Preview.app")
        let cases: [(String, RemoteLayerApprovalRequest)] = [
            ("A developer's app, you asked", RemoteLayerApprovalRequest(signer: developer, name: "Viewer", changed: false, requester: .person, icon: icon)),
            ("Built on this Mac, an agent in cmux asked",
             RemoteLayerApprovalRequest(signer: local, name: "viewer", changed: false, requester: .insideCmux("claude"), icon: nil)),
            ("A program outside cmux asked",
             RemoteLayerApprovalRequest(signer: local, name: "viewer", changed: false, requester: .outsideCmux("node"), icon: nil)),
            ("A new build of an added helper",
             RemoteLayerApprovalRequest(signer: local, name: "viewer", changed: true, requester: .insideCmux("codex"), icon: nil)),
        ]
        return cases.map { caption, request in
            let card = CmuxDialogView(dialog: .standalone(RemoteLayerApprovalPrompt.spec(request), activeLook: CmuxFloatingDialogPanel.appActiveLook,
                                                          floatsOverApps: true) { _ in })
            let ground = StandInPicture(frame: .zero)
            ground.translatesAutoresizingMaskIntoConstraints = false
            ground.addSubview(card)
            NSLayoutConstraint.activate([
                ground.widthAnchor.constraint(equalToConstant: 720),
                card.topAnchor.constraint(equalTo: ground.topAnchor, constant: 16),
                card.trailingAnchor.constraint(equalTo: ground.trailingAnchor, constant: -16),
                card.bottomAnchor.constraint(equalTo: ground.bottomAnchor, constant: -16),
            ])
            ground.layoutSubtreeIfNeeded()
            return window("Approval card: \(caption)", ground)
        }
    }

    private static func window(_ title: String, _ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.translatesAutoresizingMaskIntoConstraints ? content.frame.size : content.fittingSize)
        window.orderFrontRegardless()
        content.layoutSubtreeIfNeeded()
        return window
    }
}

/// Where a helper's picture would be (a pane's) or the window a card sits over: soft stripes, so states over a
/// picture read as over one.
private final class StandInPicture: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill() // colour-allow: a helper's own pixels, not cmux's
        bounds.fill()
        (dark ? NSColor(white: 0.21, alpha: 1) : NSColor(white: 0.88, alpha: 1)).setFill() // colour-allow: a helper's own pixels, not cmux's
        for row in stride(from: CGFloat(24), to: bounds.height, by: 36) {
            NSRect(x: 24, y: row, width: max(0, bounds.width * 0.6 - 24), height: 14).fill()
        }
    }
}
#endif
