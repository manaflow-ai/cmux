import AppKit
import CmuxNextDesign
import CmuxNextUpdater

@MainActor
final class UpdatedCardPreview: OverlayScrollView, NSTextViewDelegate {
    var onOpen: ((String?) -> Void)?
    private let rows = NSTextView()
    private var content: UpdatedCardText?
    private var measured: (width: CGFloat, scale: CGFloat, height: CGFloat)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true
        SystemScrollers.followThin(self, scrollOnly: true)
        rows.drawsBackground = false
        rows.isEditable = false
        rows.isSelectable = true
        rows.isVerticallyResizable = false
        rows.textContainer?.lineFragmentPadding = 0
        rows.textContainer?.widthTracksTextView = false
        rows.textContainer?.heightTracksTextView = false
        rows.linkTextAttributes = [:]
        rows.delegate = self
        documentView = rows
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func populate(_ text: UpdatedCardText) {
        guard content != text else { return }
        content = text
        setAccessibilityLabel(text.whatsNew)
        measured = nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        measured = nil
        superview?.needsLayout = true
    }

    func height(width: CGFloat) -> CGFloat {
        let scale = UpdatedCardView.scale
        if let measured, measured.width == width, measured.scale == scale { return measured.height }
        guard let content, let container = rows.textContainer, let manager = rows.layoutManager else { return 0 }
        if measured?.scale != scale {
            rows.textStorage?.setAttributedString(words(content))
        }
        let side = UpdatedCardView.side
        rows.textContainerInset = NSSize(width: side, height: 0)
        container.containerSize = NSSize(width: max(1, width - 2 * side), height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let height = ceil(manager.usedRect(for: container).height)
        rows.setFrameSize(NSSize(width: width, height: height))
        measured = (width, scale, height)
        return height
    }

    private func words(_ text: UpdatedCardText) -> NSAttributedString {
        let fonts = UpdatedCardView.fonts
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacingBefore = UpdatedCardView.side * 0.75
        if text.name != text.version {
            result.append(NSAttributedString(string: text.version + "\n", attributes: [.font: fonts.note, .foregroundColor: Palette.textSecondary]))
        }
        result.append(NSAttributedString(string: text.whatsNew, attributes: [.font: fonts.area, .foregroundColor: Palette.focusRing, .link: "all"]))
        for (index, change) in text.changes.enumerated() {
            result.append(NSAttributedString(string: "\n"))
            let link = String(index)
            result.append(NSAttributedString(string: change.title, attributes: [.font: fonts.area, .foregroundColor: Palette.textPrimary,
                                                                                .paragraphStyle: paragraph, .link: link]))
            if let summary = change.summary, !summary.isEmpty, summary != change.title {
                result.append(NSAttributedString(string: "\n" + summary, attributes: [.font: fonts.note, .foregroundColor: Palette.textSecondary, .link: link]))
            }
        }
        return result
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let key = link as? String else { return true }
        if key == "all" { onOpen?(nil) }
        else if let index = Int(key), let content, content.changes.indices.contains(index) { onOpen?(content.changes[index].title) }
        return true
    }
}
