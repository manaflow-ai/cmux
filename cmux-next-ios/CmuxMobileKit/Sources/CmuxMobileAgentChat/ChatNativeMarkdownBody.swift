#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import SwiftUI
import UIKit

/// A long message body in another agent's card, drawn by UIKit labels (`NativeMarkdownView`, the Feed's)
/// instead of SwiftUI `Text`. An agent's message is never folded (Aziz, 2026-12-15: "a long but important
/// message from the agent should be preserved"), and a 16 KB one laid out by SwiftUI cost 25 to 32 ms to
/// measure off screen and 57 to 64 ms the first time it scrolled in (verifier 004, 84 ms frames). Here its
/// layout is plain attributed-text work, cached per text and width, and its labels draw off the main
/// thread at commit. A hold selects text in place, as the transcript's native rows do.
///
/// `drawsCode`: an opened notice's chunk (its title, its command, the command's output as a code block)
/// draws here too, its code blocks as the transcript's native code card (`ChatCodeCardView`, `CodeCard`'s
/// look, highlighting and Copy) shown whole: the notice opens its output a chunk at a time already
/// (`ChatLongFold`), so the card has no cap of its own. As SwiftUI (`MarkdownView`, `CodeCard`), the open
/// laid the text out and its selection's TextKit pass on the tap's frame (60 to 80 ms).
struct ChatNativeMarkdownBody: UIViewRepresentable {
    let text: String
    var drawsCode = false
    @Environment(\.openURL) private var openURL
    @Environment(\.sizeCategory) private var sizeCategory
    /// Settings → Terminal → Wrap code and diff lines (the code card's lines).
    @AppStorage(CmuxMobilePreferences.Key.wrapCode) private var wrapCode = CmuxMobilePreferences.defaultWrapCode

    /// About how many characters of text one label draws (about 600 pt at a phone's width): a body's text is cut
    /// at paragraph ends into labels this long, so the one coming into view draws only its own part
    /// (`NativeMarkdownView.fillsNearWindow`).
    nonisolated static let pieceLength = 1_000

    /// Bodies longer than this draw natively; shorter ones stay `MarkdownView`.
    static let minBytes = 1_400
    /// Between a text run and a code card, as `MarkdownView`'s blocks.
    nonisolated static let blockSpacing: CGFloat = 12

    /// Whether `text` draws here: long, and only text (paragraphs, headings, lists, quotes, rules), or code
    /// blocks too with `code`. Math needs the web renderer; a table would get the Feed's grid, not the chat's
    /// (and a code block, without `code`, the Feed's card: no highlighting, no copy button, looser lines:
    /// verifier 006 on a notice's output).
    @MainActor static func draws(_ text: String, code: Bool = false) -> Bool {
        guard text.utf8.count > minBytes else { return false }
        let key = Supported(text: text, code: code)
        if let known = supported[key] { return known }
        let draws = parses(text, code: code)
        remember(key, draws: draws)
        return draws
    }
    private struct Supported: Hashable, Sendable { var text: String; var code: Bool }
    @MainActor private static var supported: [Supported: Bool] = [:]

    /// `draws`' answer, worked out on any thread.
    nonisolated private static func parses(_ text: String, code: Bool) -> Bool {
        MarkdownDocument(parsing: text).blocks.allSatisfy { block in
            switch block.kind {
            case .code: code
            case .table, .math: false
            default: !block.kind.needsWebRenderer
            }
        }
    }

    @MainActor private static func remember(_ key: Supported, draws: Bool) {
        if supported.count > 256 { supported.removeAll() }
        supported[key] = draws
    }

    /// A body laid out: its text runs (`NativeMarkdownLayout`) and code cards, top to bottom.
    struct Drawn: @unchecked Sendable {
        enum Part {
            case text(NativeMarkdownLayout, y: CGFloat)
            case code(ChatNativeLayout.Code, y: CGFloat, height: CGFloat)
        }
        var parts: [Part]
        var height: CGFloat
    }

    /// Layouts by text, width, text size and code options: SwiftUI asks for the size more than once per pass,
    /// and a row measured off screen draws the same layout when it scrolls in.
    @MainActor static func layout(_ text: String, width: CGFloat, category: UIContentSizeCategory, code: Bool = false,
                                  wrapCode: Bool = false) -> Drawn {
        let key = Key(text: text, width: (width * 3).rounded(), category: category.rawValue, code: code, wrapCode: code && wrapCode)
        if let layout = layouts[key] { return layout }
        #if DEBUG
        if madeOnMain.count > 256 { madeOnMain.removeAll() }
        madeOnMain[text, default: 0] += 1
        #endif
        let layout = makeLayout(text, width: width, category: category, code: code, wrapCode: wrapCode)
        keep(layout, key)
        return layout
    }
    #if DEBUG
    /// Layouts made here, on the main thread, because none was kept, by text (tests).
    @MainActor private(set) static var madeOnMain: [String: Int] = [:]
    #endif

    /// Lines 5 pt apart, as the chat's SwiftUI `InlineText` sets them (not the Feed's 1.6 line height). Code blocks
    /// (`code`) as the transcript's code card, whole, 12 pt from the text around them.
    nonisolated static func makeLayout(_ text: String, width: CGFloat, category: UIContentSizeCategory, code: Bool,
                                       wrapCode: Bool) -> Drawn {
        let styles = NativeTextStyles(category: category)
        let lineSpacing = max(0, CmuxMobileChatPresentation.standard.proseLineHeight - styles.chatProse.lineHeight)
        guard code else {
            let layout = NativeMarkdownLayout.make(markdown: text, width: width, styles: styles, lineSpacing: lineSpacing, pieceLength: pieceLength, chat: true)
            return Drawn(parts: [.text(layout, y: 0)], height: layout.height)
        }
        var parts: [Drawn.Part] = []
        var y: CGFloat = 0
        var run: [MarkdownBlock.Kind] = []
        func place(_ height: CGFloat) -> CGFloat {
            if !parts.isEmpty { y += blockSpacing }
            defer { y += height }
            return y
        }
        func flush() {
            guard !run.isEmpty else { return }
            let layout = NativeMarkdownLayout.make(blocks: run, width: width, styles: styles, lineSpacing: lineSpacing, pieceLength: pieceLength, chat: true)
            run = []
            parts.append(.text(layout, y: place(layout.height)))
        }
        for block in MarkdownDocument(parsing: text).blocks {
            if case .code = block.kind, let card = ChatNativeLayout.make(block.kind, expanded: true, width: width, styles: styles, wrapCode: wrapCode),
               case .code(let drawn) = card.content {
                flush()
                parts.append(.code(drawn, y: place(card.height), height: card.height))
            } else {
                run.append(block.kind)
            }
        }
        flush()
        return Drawn(parts: parts, height: ceil(y))
    }

    @MainActor private static func keep(_ layout: Drawn, _ key: Key) {
        // The oldest goes first. Dropping all of them at once (as before) dropped the ones on screen and the
        // ones laid out ahead with them, so a row was laid out again on the main thread when it was measured.
        if layouts[key] == nil {
            kept.append(key)
            if kept.count > keptLimit { layouts[kept.removeFirst()] = nil }
        }
        layouts[key] = layout
    }

    /// Whether `text` has a layout kept at `width` (tests).
    @MainActor static func isLaidOut(_ text: String, width: CGFloat, category: UIContentSizeCategory, code: Bool = false,
                                     wrapCode: Bool = false) -> Bool {
        layouts[Key(text: text, width: (width * 3).rounded(), category: category.rawValue, code: code, wrapCode: code && wrapCode)] != nil
    }
    private struct Key: Hashable, Sendable {
        var text: String
        var width: CGFloat
        var category: String
        var code: Bool
        var wrapCode: Bool
    }
    @MainActor private static var layouts: [Key: Drawn] = [:]
    /// The kept layouts' keys, oldest first, and how many are kept (a 16 KB message's layout is about 100 KB).
    @MainActor private static var kept: [Key] = []
    static let keptLimit = 64

    /// Works out off the main thread whether `text` draws here and its layout at `width`, so the frame that
    /// first shows it (a folded notice opened: up to 8 KB of command output) only places views. Its parse,
    /// syntax colours and layout were 20 to 30 ms of that frame, beside the transcript's own work for the tap.
    @MainActor static func warm(_ text: String, width: CGFloat, category: UIContentSizeCategory, code: Bool = false,
                                wrapCode: Bool = false) {
        guard text.utf8.count > minBytes, width > 0, supported[Supported(text: text, code: code)] != false else { return }
        let key = Key(text: text, width: (width * 3).rounded(), category: category.rawValue, code: code, wrapCode: code && wrapCode)
        guard layouts[key] == nil, warming.insert(key).inserted else { return }
        Task { @MainActor in
            let made = await Task.detached(priority: .utility) { () -> Drawn? in
                guard parses(text, code: code) else { return nil }
                return makeLayout(text, width: width, category: category, code: code, wrapCode: wrapCode)
            }.value
            warming.remove(key)
            remember(Supported(text: text, code: code), draws: made != nil)
            if let made, layouts[key] == nil { keep(made, key) }
        }
    }
    @MainActor private static var warming: Set<Key> = []

    /// From a transcript cell's width to its agent card's body: the cell's 20 pt margins and the card's
    /// 14 pt padding, each side (`ChatSteadyHeights.measure`, `AgentIncomingCard.card`).
    static let cardBodyInset: CGFloat = 2 * 20 + 2 * 14

    /// The long body `row` draws here: another agent's one-message card (a notice folds instead,
    /// `ChatLongBody`; a card of several messages opens them one by one).
    nonisolated static func longBody(of row: ChatRow) -> String? {
        let incoming: AgentIncoming?
        switch row.kind {
        case .incoming(let card, _, _): incoming = card
        case .steer(let message): incoming = message.incoming
        default: incoming = nil
        }
        guard let incoming, !incoming.isNotice, incoming.messages.count == 1 else { return nil }
        let text = incoming.messages[0].text
        return text.utf8.count > minBytes ? text : nil
    }

    /// Whether measuring `row` in a cell `cellWidth` wide lays nothing out here on the main thread: it
    /// has no long body, or its body's parse and layout are known. When not, they are worked out off the
    /// main thread (`warm`) and the row waits for them: a 16 KB agent message laid out inside an off-screen
    /// measure took 13 to 17 ms of one frame while an older page went in (the chat bench's stream pass).
    @MainActor static func isReady(_ row: ChatRow, cellWidth: CGFloat, category: UIContentSizeCategory) -> Bool {
        guard let text = longBody(of: row) else { return true }
        let width = cellWidth - cardBodyInset
        guard width > 0 else { return true }
        if supported[Supported(text: text, code: false)] == false || isLaidOut(text, width: width, category: category) { return true }
        warm(text, width: width, category: category)
        return false
    }

    func makeUIView(context: Context) -> ChatNativeMarkdownBodyView {
        let view = ChatNativeMarkdownBodyView()
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: ChatNativeMarkdownBodyView, context: Context) {
        view.open = { url in openURL(url) }
        view.show(text, category: UIContentSizeCategory(sizeCategory), code: drawsCode, wrapCode: wrapCode)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatNativeMarkdownBodyView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let layout = Self.layout(text, width: width, category: UIContentSizeCategory(sizeCategory), code: drawsCode, wrapCode: wrapCode)
        return CGSize(width: width, height: layout.height)
    }
}

/// `ChatNativeMarkdownBody`'s view: the labels and code cards at the width it is laid out at, a hold's
/// in-place selection, and a tap on a link.
final class ChatNativeMarkdownBodyView: UIView {
    private var markdowns: [NativeMarkdownView] = []
    private var cards: [ChatCodeCardView] = []
    private var text = ""
    private var category = UIContentSizeCategory.large
    private var code = false
    private var wrapCode = false
    private var shownKey: (String, CGFloat, UIContentSizeCategory, Bool, Bool)?
    var open: (URL) -> Void = { _ in }

    private lazy var selection: InPlaceTextSelection = {
        let selection = InPlaceTextSelection(host: self) { [weak self] in self?.selectableLabels ?? [] }
        selection.shouldBegin = { [weak self] point in self?.link(at: point) == nil }
        // The transcript does not scroll under the finger while it drags the selection out.
        selection.onChange = { [weak self] selecting in
            guard selecting, let list = self?.enclosingScrollView() else { return }
            list.panGestureRecognizer.isEnabled = false
            list.panGestureRecognizer.isEnabled = true
        }
        return selection
    }()

    /// The text a hold selects from: every run's labels and every code card's code.
    private var selectableLabels: [UILabel] {
        markdowns.filter { !$0.isHidden }.flatMap(\.selectableLabels) + cards.filter { !$0.isHidden }.flatMap(\.codeLabels)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
        _ = selection
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ text: String, category: UIContentSizeCategory, code: Bool = false, wrapCode: Bool = false) {
        guard text != self.text || category != self.category || code != self.code || wrapCode != self.wrapCode else { return }
        self.text = text
        self.category = category
        self.code = code
        self.wrapCode = wrapCode
        selection.end()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 0 else { return }
        if let shownKey, shownKey.0 == text, abs(shownKey.1 - width) < 0.5, shownKey.2 == category, shownKey.3 == code,
           shownKey.4 == wrapCode { return }
        shownKey = (text, width, category, code, wrapCode)
        apply(ChatNativeMarkdownBody.layout(text, width: width, category: category, code: code, wrapCode: wrapCode), width: width)
    }

    private func apply(_ drawn: ChatNativeMarkdownBody.Drawn, width: CGFloat) {
        var runs = 0, codes = 0
        for part in drawn.parts {
            switch part {
            case .text(let layout, let y):
                if runs == markdowns.count {
                    let view = NativeMarkdownView()
                    // Up to 9,000 pt of text: only what is near the screen is drawn at once.
                    view.fillsNearWindow = true
                    markdowns.append(view)
                    addSubview(view)
                }
                let view = markdowns[runs]
                view.isHidden = false
                view.frame = CGRect(x: 0, y: y, width: width, height: layout.height)
                view.apply(layout)
                runs += 1
            case .code(let layout, let y, let height):
                if codes == cards.count {
                    let card = ChatCodeCardView()
                    cards.append(card)
                    addSubview(card)
                }
                let card = cards[codes]
                card.isHidden = false
                card.frame = CGRect(x: 0, y: y, width: width, height: height)
                card.apply(layout, showAll: {})
                codes += 1
            }
        }
        for view in markdowns[runs...] { view.isHidden = true }
        for card in cards[codes...] { card.isHidden = true }
    }

    /// The link at `point` (in this view), if a run's text has one there.
    func link(at point: CGPoint) -> URL? {
        for view in markdowns where !view.isHidden && view.frame.contains(point) {
            if let url = view.link(at: convert(point, to: view)) { return url }
        }
        return nil
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard !selection.isSelecting else {
            selection.end()
            return
        }
        if let url = link(at: tap.location(in: self)) { open(url) }
    }

    private func enclosingScrollView() -> UIScrollView? {
        var view = superview
        while let current = view, !(current is UICollectionView) { view = current.superview }
        return view as? UIScrollView
    }
}
#endif
