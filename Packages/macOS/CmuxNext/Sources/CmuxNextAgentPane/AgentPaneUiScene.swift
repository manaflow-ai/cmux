#if DEBUG
public import AppKit
public import CmuxNextDesign

/// DEBUG ONLY: the UI shell's AgentPane scene (Prototypes/UiLayerHost `cmux-ui-agentpane --shoot DIR --scene
/// agentpane-native`, goal auto-ui-preview-under-60s): the pane's native AppKit parts with fixture data, the
/// Session Info panel (subagents, a waiting ask, a failed check) and the Computer use act-as-me card, each in a
/// window of its own. The chat itself is a web page (the web gallery draws it); a push to CmuxNextAgentPane gets
/// its before and after of the native parts from these, built without the app.
@MainActor
public struct AgentPaneUiScene {
    public init() {}
    static let info: [String: Any] = [
        "open": true, "width": 320.0, "top": 28.0, "side": 0.0, "label": "Session Info",
        "sections": [
            [
                "id": "subagents", "group": "running", "title": "Subagents", "meta": "2 running",
                "open": true, "foldable": true,
                "rows": [
                    ["id": "a1", "title": "rail-fix", "tone": "running", "action": "subagents.open:a1",
                     "buttons": [["label": "Stop", "action": "subagents.stop:a1"]]],
                    ["id": "a2", "title": "docs pass", "tone": "running", "action": "subagents.open:a2"],
                    ["id": "a3", "title": "bench rerun", "tone": "done", "action": "subagents.open:a3"],
                ],
            ],
            [
                "id": "asks", "group": "waiting", "title": "Waiting on you", "meta": "1",
                "open": true, "foldable": true,
                "rows": [["id": "q1", "title": "Allow edits to Package.swift?", "tone": "waiting",
                          "action": "asks.open:q1"]],
            ],
            [
                "id": "checks", "group": "failed", "title": "Checks", "meta": "1 failed",
                "open": true, "foldable": true,
                "rows": [["id": "c1", "title": "swift test CmuxNextAgentPane", "tone": "failed",
                          "action": "checks.open:c1"]],
            ],
        ],
    ]

    /// Opens the scene's windows (each a new window: the shooter draws every window a scene opens) and returns what
    /// the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        var held: [AnyObject] = []
        let store = AgentPaneSessionInfoStore()
        let panel = AgentPaneSessionInfoPanel(store: store)
        store.update(AgentPaneSessionInfoModel.decode(info))
        let height = max(160, min(560, panel.fittingHeight(forWidth: 320)))
        held.append(open(panel, title: "Session Info", size: NSSize(width: 320, height: height)))
        held.append(store)

        let card = AgentPaneActAsMeCardView(grant: AgentPaneActAsMe(store: .memory()))
        held.append(open(card, title: "Act as me", size: card.frame.size))
        return held
    }

    /// DEBUG fixture states for native AgentPane changes that are not part of the overview scene.
    /// The fixtures use the shipped state and placement values so a change to those models still
    /// gets a deterministic before and after without opening a real chat or daemon session.
    public static func show(variant: String) -> [AnyObject] {
        switch variant {
        case "header":
            let state = AgentPaneHeaderState(pinned: true, sideTabs: true, lit: ["splitRight"], floatingChat: true,
                                              sessionInfo: true)
            let view = AgentPanePreviewView(title: "Agent header", rows: [
                ("Workspace", "cmux NEXT · 3 chats"),
                ("Pinned", state.pinned ? "On" : "Off"),
                ("Side tabs", state.sideTabs ? "Visible" : "Hidden"),
                ("Open splits", state.lit.joined(separator: ", ")),
                ("Header controls", state.headerControls.rawValue),
                ("Top-right layout", state.topRightLayout.rawValue),
            ], buttons: ["Session Info", "More"])
            return [open(view, title: "Header", size: view.frame.size)]
        case "placement":
            let document = RightPanePlacement.decide(kind: .documents, identity: "changes", chatWidth: 760,
                                                     rightColumnWidth: 520)
            let session = RightPanePlacement.decide(kind: .session, identity: "agent-2", chatWidth: 760,
                                                    rightColumnWidth: 520,
                                                    documents: .init(tabs: [.init(id: "changes")], active: "changes"))
            let narrow = RightPanePlacement.decide(kind: .session, identity: "agent-3", chatWidth: 430,
                                                   rightColumnWidth: 390)
            let view = AgentPanePreviewView(title: "Right pane placement", rows: [
                ("Document", placementLabel(document)),
                ("First session", placementLabel(session)),
                ("Narrow layout", placementLabel(narrow)),
            ], buttons: ["Open changes", "Open session"])
            return [open(view, title: "Placement", size: view.frame.size)]
        case "permission-card":
            let approval = AgentApproval(session: "session-demo", permission: "permission-demo",
                                         digest: "fixture-digest", summary: "Run the selected command in the workspace",
                                         alwaysOffered: true)
            let view = AgentPanePreviewView(title: "Permission requested", rows: [
                ("Session", approval.session),
                ("Request", approval.summary),
                ("Always allow", approval.alwaysOffered ? "Available" : "Unavailable"),
            ], buttons: ["Deny", "Allow once", "Always allow"])
            return [open(view, title: "Permission", size: view.frame.size)]
        default:
            return show()
        }
    }

    private static func placementLabel(_ decision: RightPanePlacement.Decision) -> String {
        switch decision {
        case .createRightColumn: "Create right column"
        case let .openTab(kind, anchor): tabLabel(kind, after: anchor)
        case .splitSessionsBelowDocuments: "Split below documents"
        case let .selectExisting(id): "Select \(id)"
        case let .openTabWithoutSplit(kind, anchor): "\(tabLabel(kind, after: anchor)) without splitting"
        case .openInChat: "Open in chat"
        }
    }

    private static func tabLabel(_ kind: RightPanePlacement.Kind, after anchor: String?) -> String {
        let tab = kind == .documents ? "Document tab" : "Session tab"
        return anchor.map { "\(tab) after \($0)" } ?? tab
    }

    private static func open(_ view: NSView, title: String, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = "AgentPane: \(title)"
        window.isReleasedWhenClosed = false
        view.frame = NSRect(origin: .zero, size: size)
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        return window
    }
}

/// Small AppKit-only fixture chrome used by the native state variants above.
@MainActor
private final class AgentPanePreviewView: NSView {
    init(title: String, rows: [(String, String)], buttons: [String]) {
        let rowHeight: CGFloat = 28
        let height = 76 + CGFloat(rows.count) * rowHeight + 48
        super.init(frame: NSRect(x: 0, y: 0, width: 460, height: height))
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = Typography.system(size: TypeScale.heading, weight: TypeScale.emphasis)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (label, value) in rows {
            let line = NSTextField(labelWithString: "\(label)  \(value)")
            line.font = Typography.system(size: TypeScale.detail)
            line.lineBreakMode = .byTruncatingTail
            line.translatesAutoresizingMaskIntoConstraints = false
            line.widthAnchor.constraint(equalToConstant: 420).isActive = true
            stack.addArrangedSubview(line)
        }

        let buttonRow = NSStackView()
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        for title in buttons {
            let button = NSButton(title: title, target: nil, action: nil)
            button.bezelStyle = .rounded
            buttonRow.addArrangedSubview(button)
        }

        addSubview(titleLabel)
        addSubview(stack)
        addSubview(buttonRow)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 16),
            buttonRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            buttonRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
#endif
