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
struct ChatNativeMarkdownBody: UIViewRepresentable {
    let text: String
    @Environment(\.openURL) private var openURL
    @Environment(\.sizeCategory) private var sizeCategory

    /// Bodies longer than this draw natively; shorter ones stay `MarkdownView`.
    static let minBytes = 1_400

    /// Whether `text` draws here: long, and only text (paragraphs, headings, lists, quotes, rules). Math needs
    /// the web renderer, and a code block or a table would get the Feed's card, not the chat's `CodeCard`
    /// (no highlighting, no copy button, looser lines: verifier 006 on a notice's output).
    @MainActor static func draws(_ text: String) -> Bool {
        guard text.utf8.count > minBytes else { return false }
        if let known = supported[text] { return known }
        let draws = parses(text)
        remember(text, draws: draws)
        return draws
    }
    @MainActor private static var supported: [String: Bool] = [:]

    /// `draws`' answer, worked out on any thread.
    nonisolated private static func parses(_ text: String) -> Bool {
        MarkdownDocument(parsing: text).blocks.allSatisfy { block in
            switch block.kind {
            case .code, .table, .math: false
            default: !block.kind.needsWebRenderer
            }
        }
    }

    @MainActor private static func remember(_ text: String, draws: Bool) {
        if supported.count > 64 { supported.removeAll() }
        supported[text] = draws
    }

    /// Works out off the main thread whether `text` draws here and its layout at `width`, so the frame that
    /// first shows it (a folded notice opened: 8 KB of command output) only places labels. Its parse and
    /// layout were 20 to 30 ms of that frame, beside the transcript's own work for the tap.
    @MainActor static func warm(_ text: String, width: CGFloat, category: UIContentSizeCategory) {
        guard text.utf8.count > minBytes, width > 0, supported[text] != false else { return }
        let key = Key(text: text, width: (width * 3).rounded(), category: category.rawValue)
        guard layouts[key] == nil, warming.insert(key).inserted else { return }
        Task { @MainActor in
            let made = await Task.detached(priority: .utility) { () -> NativeMarkdownLayout? in
                guard parses(text) else { return nil }
                return makeLayout(text, width: width, category: category)
            }.value
            warming.remove(key)
            remember(text, draws: made != nil)
            if let made, layouts[key] == nil { keep(made, key) }
        }
    }
    @MainActor private static var warming: Set<Key> = []

    /// Layouts by text, width and text size: SwiftUI asks for the size more than once per pass, and a row
    /// measured off screen draws the same layout when it scrolls in.
    @MainActor static func layout(_ text: String, width: CGFloat, category: UIContentSizeCategory) -> NativeMarkdownLayout {
        let key = Key(text: text, width: (width * 3).rounded(), category: category.rawValue)
        if let layout = layouts[key] { return layout }
        let layout = makeLayout(text, width: width, category: category)
        keep(layout, key)
        return layout
    }

    /// Lines 5 pt apart, as the chat's SwiftUI `InlineText` sets them (not the Feed's 1.6 line height).
    nonisolated private static func makeLayout(_ text: String, width: CGFloat, category: UIContentSizeCategory) -> NativeMarkdownLayout {
        NativeMarkdownLayout.make(markdown: text, width: width, styles: NativeTextStyles(category: category), lineSpacing: 5)
    }

    @MainActor private static func keep(_ layout: NativeMarkdownLayout, _ key: Key) {
        if layouts.count > 48 { layouts.removeAll() }
        layouts[key] = layout
    }
    /// Whether `text` has a layout kept at `width` (tests).
    @MainActor static func isLaidOut(_ text: String, width: CGFloat, category: UIContentSizeCategory) -> Bool {
        layouts[Key(text: text, width: (width * 3).rounded(), category: category.rawValue)] != nil
    }
    private struct Key: Hashable, Sendable { var text: String; var width: CGFloat; var category: String }
    @MainActor private static var layouts: [Key: NativeMarkdownLayout] = [:]

    func makeUIView(context: Context) -> ChatNativeMarkdownBodyView {
        let view = ChatNativeMarkdownBodyView()
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: ChatNativeMarkdownBodyView, context: Context) {
        view.open = { url in openURL(url) }
        view.show(text, category: UIContentSizeCategory(sizeCategory))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatNativeMarkdownBodyView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let layout = Self.layout(text, width: width, category: UIContentSizeCategory(sizeCategory))
        return CGSize(width: width, height: layout.height)
    }
}

/// `ChatNativeMarkdownBody`'s view: the labels at the width it is laid out at, a hold's in-place selection,
/// and a tap on a link.
final class ChatNativeMarkdownBodyView: UIView {
    private let markdown = NativeMarkdownView()
    private var text = ""
    private var category = UIContentSizeCategory.large
    private var shownKey: (String, CGFloat, UIContentSizeCategory)?
    var open: (URL) -> Void = { _ in }

    private lazy var selection: InPlaceTextSelection = {
        let selection = InPlaceTextSelection(host: markdown) { [weak self] in self?.markdown.selectableLabels ?? [] }
        selection.shouldBegin = { [weak self] point in self?.markdown.link(at: point) == nil }
        // The transcript does not scroll under the finger while it drags the selection out.
        selection.onChange = { [weak self] selecting in
            guard selecting, let list = self?.enclosingScrollView() else { return }
            list.panGestureRecognizer.isEnabled = false
            list.panGestureRecognizer.isEnabled = true
        }
        return selection
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(markdown)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
        _ = selection
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ text: String, category: UIContentSizeCategory) {
        guard text != self.text || category != self.category else { return }
        self.text = text
        self.category = category
        selection.end()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 0 else { return }
        markdown.frame = bounds
        if let shownKey, shownKey.0 == text, abs(shownKey.1 - width) < 0.5, shownKey.2 == category { return }
        shownKey = (text, width, category)
        markdown.apply(ChatNativeMarkdownBody.layout(text, width: width, category: category))
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard !selection.isSelecting else {
            selection.end()
            return
        }
        if let url = markdown.link(at: tap.location(in: markdown)) { open(url) }
    }

    private func enclosingScrollView() -> UIScrollView? {
        var view = superview
        while let current = view, !(current is UICollectionView) { view = current.superview }
        return view as? UIScrollView
    }
}
#endif
