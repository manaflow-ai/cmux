#if os(iOS)
import UIKit

/// Engine D's scroll view: a read-only, selectable TextKit 2 text view over the transcript document.
///
/// TextKit 2 lays out only the fragments around the viewport and estimates the rest, so a layout
/// pass can move every fragment below one whose estimate it just replaced. A reader scrolled up
/// keeps their row where it is drawn: each layout pass notes the first row under the header before
/// TextKit lays out, and moves the content offset by however far that row moved (`restore`). The
/// same anchor is taken before the document's own edits (`preserveAnchor`).
@MainActor
final class EngineDTextView: UITextView {
    weak var document: EngineDDocument?
    /// The top of what shows (content coordinates): the content offset plus the header.
    var visibleTop: () -> CGFloat = { 0 }
    /// Whether the reader's row is kept (a reader following the newest row is placed by the
    /// controller instead).
    var holdsAnchor: () -> Bool = { false }
    /// After every layout pass (the controller places the content against the composer).
    var didLayout: () -> Void = {}
    private var pendingAnchor: EngineDAnchor?
    private var restoring = false
    /// Anchor corrections made, and their total distance (the bench's "viewport estimate" meter).
    private(set) var anchorCorrections = 0
    private(set) var anchorCorrectionDistance: CGFloat = 0

    init() {
        let layoutManager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container
        let storage = NSTextContentStorage()
        storage.addTextLayoutManager(layoutManager)
        storage.primaryTextLayoutManager = layoutManager
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isScrollEnabled = true
        dataDetectorTypes = []
        adjustsFontForContentSizeCategory = false
        textContainerInset = UIEdgeInsets(top: 0, left: Self.margin, bottom: 0, right: Self.margin)
        contentInsetAdjustmentBehavior = .never
        keyboardDismissMode = .interactive
        alwaysBounceVertical = true
        linkTextAttributes = [.foregroundColor: UIColor.label, .underlineStyle: NSUnderlineStyle.single.rawValue]
        // The rows are the elements VoiceOver visits (`accessibilityElements`), not one text field.
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The text column's side margins (the current engine's rows' 20 pt).
    static let margin: CGFloat = 20

    /// The row the next layout pass keeps in place (nil: none held).
    var heldAnchorRowID: String? { pendingAnchor?.rowID }

    /// Keeps the reader's row through the next layout pass (taken now, before an edit moves it).
    func preserveAnchor() {
        guard pendingAnchor == nil, holdsAnchor(), let document else { return }
        pendingAnchor = document.anchor(visibleTop: visibleTop())
    }

    override func layoutSubviews() {
        let began = document?.meter.begin()
        defer { if let began { document?.meter.end("layoutSubviews", began) } }
        if pendingAnchor == nil, !restoring, holdsAnchor(), bounds.height > 0 {
            pendingAnchor = document?.anchor(visibleTop: visibleTop())
        }
        super.layoutSubviews()
        // What the cards may show in (a screen and a half above and below) is laid out before the
        // reader's row is put back: laying it out moves the rows under it, which the restore takes back.
        document?.layOut(around: bounds.insetBy(dx: 0, dy: -bounds.height * 1.5))
        if let anchor = pendingAnchor {
            pendingAnchor = nil
            restore(anchor)
        }
        // The cards around what shows, at their attachments' frames in this pass (a screen above
        // and below, so a scroll never reveals a card that is not there yet).
        document?.placeCards(in: bounds.insetBy(dx: 0, dy: -bounds.height))
        didLayout()
    }

    private func restore(_ anchor: EngineDAnchor) {
        guard holdsAnchor(), let top = document?.top(of: anchor.rowID) else { return }
        let delta = (top - visibleTop()) - anchor.offset
        guard abs(delta) > 0.25 else { return }
        restoring = true
        contentOffset.y += delta
        restoring = false
        anchorCorrections += 1
        anchorCorrectionDistance += abs(delta)
    }

    // MARK: Copy

    /// The selection as text, a card as its own text (a code card's code, a prompt's text).
    override func copy(_ sender: Any?) {
        guard selectedRange.length > 0, let document else { return super.copy(sender) }
        UIPasteboard.general.string = document.copyText(in: selectedRange)
    }

    // MARK: Accessibility

    private var elements: [String: EngineDRowElement] = [:]

    /// One element per message row (a prompt, a block of an answer) with Copy and Retry, and each
    /// card's own controls, for the rows within a screen of what shows.
    override var accessibilityElements: [Any]? {
        get {
            guard let document else { return nil }
            let around = bounds.insetBy(dx: 0, dy: -bounds.height)
            var out: [Any] = []
            var live: [String: EngineDRowElement] = [:]
            for (id, frame) in document.laidOutRows(in: around) {
                guard let row = document.rows[id] else { continue }
                if let card = document.cardView(for: id), !EngineDRowElement.isMessage(row) {
                    out += card.cardElements
                    continue
                }
                let element = elements[id] ?? EngineDRowElement(accessibilityContainer: self)
                element.configure(row: row, id: id, document: document)
                element.accessibilityFrameInContainerSpace = frame
                live[id] = element
                out.append(element)
            }
            elements = live
            return out
        }
        set {}
    }
}

/// A message row for VoiceOver: the prompt or the answer block's text, with Copy, and Retry on an
/// answer (`AgentChatStore.retry`) and Edit and Resend on the last prompt.
@MainActor
final class EngineDRowElement: UIAccessibilityElement {
    static func isMessage(_ row: ChatRow) -> Bool {
        switch row.kind {
        case .prompt, .block: true
        default: false
        }
    }

    func configure(row: ChatRow, id: String, document: EngineDDocument) {
        let text = document.plainText(of: id)
        var traits: UIAccessibilityTraits = .staticText
        var actions: [UIAccessibilityCustomAction] = []
        let context = document.context
        switch row.kind {
        case .prompt(let prompt, _, _, let isLast):
            accessibilityLabel = String(localized: "mobile.agentChat.row.you", defaultValue: "You: \(prompt)", bundle: .module)
            actions.append(UIAccessibilityCustomAction(name: String(localized: "mobile.agentChat.row.copy", defaultValue: "Copy", bundle: .module)) { _ in
                UIPasteboard.general.string = prompt
                return true
            })
            if isLast {
                let turnID = row.turnID
                actions.append(UIAccessibilityCustomAction(name: String(localized: "mobile.agentChat.row.editAndResend", defaultValue: "Edit and Resend", bundle: .module)) { _ in
                    context.editAndResend(turnID: turnID)
                    return true
                })
            }
        case .block(let messageID, let block):
            accessibilityLabel = text
            if case .heading = block.kind { traits.insert(.header) }
            actions.append(UIAccessibilityCustomAction(name: String(localized: "mobile.agentChat.row.copy", defaultValue: "Copy", bundle: .module)) { _ in
                UIPasteboard.general.string = context.messageText(messageID)
                return true
            })
            if let turn = document.turn(of: id), !document.store.isRunning || document.store.turns.last?.id != turn.id {
                let store = document.store
                actions.append(UIAccessibilityCustomAction(name: String(localized: "mobile.agentChat.row.retry", defaultValue: "Retry", bundle: .module)) { _ in
                    store.retry(turn)
                    return true
                })
            }
        default:
            accessibilityLabel = text
        }
        accessibilityTraits = traits
        accessibilityCustomActions = actions
        accessibilityIdentifier = "chat.row.\(id)"
    }
}
#endif
