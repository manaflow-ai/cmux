import AppKit
import CmuxNextDesign

/// A selectable text document instead of a view hierarchy per token. Links
/// to commands are generated locally. Agent text is never a command target.
final class StudioTranscript: NSScrollView, NSTextViewDelegate {
    enum Action { case previous, terminal, url(URL) }
    var action: ((Action) -> Void)?
    private let body = NSTextView()
    private var expanded = Set<Int>()
    private var lastRevision = -1
    private var lastPending: StudioSubmission?
    private var lastAgent = ""
    private weak var lastLog: StudioLog?
    private var links = [String: () -> Void]()

    init() {
        super.init(frame:.zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        body.drawsBackground = false
        body.isEditable = false
        body.isSelectable = true
        body.usesFindBar = true
        body.isRichText = true
        body.isVerticallyResizable = true
        body.isHorizontallyResizable = false
        body.minSize = .zero
        body.maxSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        body.autoresizingMask = [.width]
        body.textContainer?.containerSize = NSSize(width:400,height:CGFloat.greatestFiniteMagnitude)
        body.textContainer?.widthTracksTextView = true
        body.textContainer?.lineFragmentPadding = 2
        body.textContainerInset = NSSize(width:0,height:8)
        body.delegate = self
        body.setAccessibilityLabel("Conversation")
        body.linkTextAttributes = [.foregroundColor:NSColor.controlAccentColor,.cursor:NSCursor.pointingHand]
        documentView = body
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        if abs(contentSize.width - body.frame.width) > 0.5 { body.setFrameSize(NSSize(width:contentSize.width,height:body.frame.height)) }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let value = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
        if let callback = links[value] { callback() }
        else if let url = URL(string:value), ["http", "https"].contains(url.scheme?.lowercased() ?? "") { action?(.url(url)) }
        return true
    }

    func find(_ action: NSTextFinder.Action) {
        let command = NSMenuItem()
        command.tag = Int(action.rawValue)
        body.performTextFinderAction(command)
    }

    func reset() {
        links.removeAll()
        lastRevision = -1
        expanded.removeAll()
        lastPending = nil
        lastLog = nil
        body.string = ""
    }

    func render(log: StudioLog, pending: StudioSubmission?, agent: String) {
        guard lastLog !== log || lastRevision != log.revision || lastPending?.id != pending?.id || lastAgent != agent else { return }
        let follow = lastLog !== log || body.bounds.height - documentVisibleRect.maxY < 54
        let oldHeight = body.bounds.height
        let oldScroll = documentVisibleRect.origin
        let oldSelection = body.selectedRange()
        let previous = log.previous
        let paged = previous > 0 && log.first < previous
        log.previous = log.first
        lastLog = log
        lastRevision = log.revision
        lastPending = pending
        lastAgent = agent
        links.removeAll()
        let text = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3.5
        paragraph.paragraphSpacing = 8
        paragraph.lineBreakMode = .byWordWrapping
        func append(_ string: String, font: NSFont = .systemFont(ofSize: TypeScale.body), color: NSColor = .labelColor, click: (() -> Void)? = nil) {
            var attributes: [NSAttributedString.Key:Any] = [.font:font, .foregroundColor:color, .paragraphStyle:paragraph]
            if let click {
                let key = "cmux-internal-action:" + StudioKey.make()
                links[key] = click
                attributes[.link] = key
            }
            text.append(NSAttributedString(string:string + "\n", attributes:attributes))
        }
        let small = NSFont.systemFont(ofSize: TypeScale.detail,weight: TypeScale.emphasis)
        let mono = NSFont.monospacedSystemFont(ofSize: TypeScale.detail,weight: TypeScale.regular)
        if log.more { append("Load earlier messages", font:small) { [weak self] in self?.action?(.previous) } }
        for row in log.visibleRows() {
            switch row.kind {
            case "user":
                append("You", font:small, color:.secondaryLabelColor)
                append(row.text, font:.systemFont(ofSize: TypeScale.body,weight: TypeScale.emphasis))
            case "text":
                append(agent,font:small,color:.secondaryLabelColor)
                let pieces = row.text.components(separatedBy:"```")
                for (i, piece) in pieces.enumerated() where !piece.isEmpty {
                    if i % 2 == 1 { append(piece, font:mono) }
                    else {
                        let start = text.length
                        append(piece)
                        if piece.utf8.count < 64000, let scanner = try? NSDataDetector(types:NSTextCheckingResult.CheckingType.link.rawValue) {
                            for link in scanner.matches(in:piece,range:NSRange(location:0,length:(piece as NSString).length)) {
                                if let url = link.url, ["https","http"].contains(url.scheme ?? "") {
                                    text.addAttribute(.link, value:url, range:NSRange(location:link.range.location + start, length:link.range.length))
                                }
                            }
                        }
                    }
                }
            case "tool", "result", "plan", "diff":
                let open = expanded.contains(row.seq)
                let name = row.label.isEmpty ? row.kind.capitalized : row.label
                append((open ? "▾  " : "▸  ") + name,font:small) { [weak self] in self?.toggle(row.seq) }
                if open { append(row.text,font:mono) }
            case "question", "approval", "answer":
                append(row.kind == "approval" ? "Permission requested" : row.kind.capitalized,font:small,color:.secondaryLabelColor)
                append(row.text)
            case "interrupted", "failed":
                append(row.text.isEmpty ? "This turn stopped." : row.text,color:.systemRed)
                append("Open terminal",font:small) { [weak self] in self?.action?(.terminal) }
            default:
                append(row.text.isEmpty ? row.kind.capitalized : row.text,font:small,color:.secondaryLabelColor)
            }
        }
        if let pending {
            append("You", font:small, color:.secondaryLabelColor)
            append(pending.text)
        }
        body.textStorage?.setAttributedString(text)
        if oldSelection.length > 0 && NSMaxRange(oldSelection) <= text.length { body.setSelectedRange(oldSelection) }
        if paged {
            if let container = body.textContainer { body.layoutManager?.ensureLayout(for:container) }
            contentView.scroll(to:NSPoint(x:0,y:oldScroll.y + body.bounds.height - oldHeight))
        } else if follow {
            body.scrollRangeToVisible(NSRange(location:text.length,length:0))
        } else {
            contentView.scroll(to:oldScroll)
        }
    }

    private func toggle(_ seq: Int) {
        guard let lastLog else { return }
        if !expanded.insert(seq).inserted { expanded.remove(seq) }
        lastRevision = -1
        render(log:lastLog,pending:lastPending,agent:lastAgent)
    }
}
