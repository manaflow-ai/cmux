#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxMobileModel
import SwiftUI
import UIKit

/// Where the reader is: a row and its top's distance from the top of what shows. Kept through every
/// edit and layout pass of a reader scrolled up, so nothing they read moves (`EngineDTextView`).
struct EngineDAnchor: Equatable {
    var rowID: String
    var offset: CGFloat
}

/// Engine D's transcript: the agent chat's rows (the current engine's `ChatTranscriptBuilder`) as one
/// TextKit 2 document. Answer text (paragraphs, headings, lists, quotes) is text in the document, so a
/// selection runs across blocks and messages; every other row is an `EngineDAttachment`. Each row is a
/// run of whole paragraphs, so a row's characters are replaced on their own: a streamed token edits
/// the streaming block's paragraph in place and TextKit lays out that paragraph again.
@MainActor
final class EngineDDocument {
    private(set) var store: AgentChatStore
    let surface: AgentChatSurface
    private(set) var context: ChatRowContext
    private var source: ChatTranscriptSource
    private var builder: ChatTranscriptBuilder
    let layouts = ChatNativeLayouts()
    private var revisions = ChatRowRevisions()
    unowned let textView: EngineDTextView
    private var contentStorage: NSTextContentStorage
    private var layoutManager: NSTextLayoutManager

    /// The rows in document order, their lengths in characters, and where each starts.
    private(set) var ids: [String] = []
    private var lengths: [Int] = []
    private var starts: [Int] = []
    private var index: [String: Int] = [:]
    private(set) var rows: [String: ChatRow] = [:]
    private var inline: [String: Bool] = [:]
    private var folds: [String: Int] = [:]
    private var natives: [String: Bool] = [:]
    private var attachments: [String: EngineDAttachment] = [:]
    private var turnGenerations: [String: Int] = [:]
    private let tail: EngineDAttachment
    private var shownDisclosures = -1
    private var appliedHeldRefresh = 0
    private var loaded = false
    /// The text styles the document was built with (a new text size builds it again).
    private var category: UIContentSizeCategory = .large
    private var wrapCode = false
    private lazy var measuringHost = UIHostingController(rootView: AnyView(EmptyView()))
    /// Called after every edit the document made (the controller places the content again).
    var didChange: () -> Void = {}
    /// Rows a reload weighed (tests and the bench log).
    private(set) var reloads = 0
    private(set) var rowsReplaced = 0
    /// Main-thread time by section (the bench's `engine` counters).
    let meter = EngineDMeter()
    /// The card views in the text view now (`placeCards`).
    private var placedViews: [ObjectIdentifier: EngineDRowView] = [:]

    init(store: AgentChatStore, surface: AgentChatSurface, textView: EngineDTextView) {
        self.store = store
        self.surface = surface
        self.textView = textView
        let source = ChatTranscriptSource.chat(store)
        self.source = source
        context = ChatRowContext(store: store, surface: surface, turns: source.turns)
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        contentStorage = textView.textLayoutManager!.textContentManager as! NSTextContentStorage
        layoutManager = textView.textLayoutManager!
        tail = EngineDAttachment(rowID: EngineDAttachment.tailID, document: nil)
        tail.fixedHeight = 24
        tail.document = self
        MemoryPressure.shared.register(self) { [weak self] in self?.relieveMemoryPressure() }
        store.shown(by: self)
    }

    /// The tab's session was replaced: the new store's rows.
    func show(store: AgentChatStore) {
        guard store !== self.store else { return }
        self.store.hidden(by: self)
        store.shown(by: self)
        self.store = store
        source = .chat(store)
        let foldHold = context.foldHold
        context = ChatRowContext(store: store, surface: surface, turns: source.turns)
        context.foldHold = foldHold
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        clear()
        observe()
        reload()
    }

    func start() {
        observe()
        reload()
    }

    // MARK: Environment

    /// The text column's width (the container's, less its insets) and the text size: a change lays
    /// every row out again.
    func setEnvironment(width: CGFloat, category: UIContentSizeCategory) {
        guard width > 0 else { return }
        let wrap = CmuxMobilePreferences.wrapCode()
        let environment = ChatNativeEnvironment(width: width, category: category, wrapCode: wrap)
        guard environment != layouts.environment else { return }
        let rebuild = loaded && (category != self.category || wrap != wrapCode)
        layouts.environment = environment
        self.category = category
        wrapCode = wrap
        for attachment in attachments.values { attachment.measured = nil }
        if rebuild {
            clear()
            reload()
        } else if loaded {
            layoutManager.invalidateLayout(for: contentStorage.documentRange)
            textView.setNeedsLayout()
        }
    }

    private func clear() {
        for attachment in attachments.values { attachment.rowView?.removeFromSuperview() }
        ids = []
        lengths = []
        starts = []
        index = [:]
        rows = [:]
        inline = [:]
        folds = [:]
        natives = [:]
        attachments = [:]
        placedViews = [:]
        spareNative = []
        spareHosted = []
        turnGenerations = [:]
        revisions.removeAll()
        layouts.reset()
        loaded = false
    }

    // MARK: Store changes

    private func observe() {
        let store = store
        let surface = surface
        let source = source
        withObservationTracking {
            _ = source.turns()
            _ = store.pendingPermission?.request.id
            _ = store.pendingQuestion?.id
            _ = surface.permissionBarHidden
            _ = store.diffs.version
            _ = surface.holdsTranscript
            _ = surface.heldRefresh
            _ = surface.disclosures.revision
            _ = store.hasEarlierHistory
        } onChange: { [weak self, weak store, weak surface] in
            Task { @MainActor [weak self, weak store, weak surface] in
                guard let self, let store, let surface, self.store === store else { return }
                self.observe()
                if surface.holdsTranscript, surface.heldRefresh == self.appliedHeldRefresh {
                    surface.noteHeldChange()
                    return
                }
                self.appliedHeldRefresh = surface.heldRefresh
                self.reload()
            }
        }
    }

    /// Builds the rows and edits the document to match: removed rows' characters go, new rows'
    /// come in, a changed row's are replaced. A reader scrolled up keeps the row they read where
    /// it is drawn (`EngineDTextView.preserveAnchor`).
    func reload() {
        guard layouts.environment != nil else { return }
        reloads += 1
        let began = meter.begin()
        defer { meter.end("reload", began) }
        // A long chat opened at its newest turn keeps only its window resident (as the current
        // engine does once it rests): the document holds what the store holds.
        if !loaded { spillIfResting() }
        let disclosures = surface.disclosures.revision
        let disclosuresChanged = disclosures != shownDisclosures
        shownDisclosures = disclosures
        let built = builder.build(turns: source.turns(), pendingPermission: store.pendingPermission,
                                  askOpen: store.pendingPermission != nil || store.pendingQuestion != nil,
                                  permissionBarHidden: surface.permissionBarHidden,
                                  earlierHistory: store.hasEarlierHistory)
        var newRows: [ChatRow] = []
        var changed: Set<String> = []
        var seen: Set<String> = []
        var generations: [String: Int] = [:]
        for turn in built {
            let same = turnGenerations[turn.turnID] == turn.generation
            generations[turn.turnID] = turn.generation
            for var row in turn.rows {
                if !seen.insert(row.id).inserted {
                    var n = 2
                    while seen.contains("\(row.id)~\(n)") { n += 1 }
                    row.id = "\(row.id)~\(n)"
                    seen.insert(row.id)
                }
                if !same, let old = rows[row.id], old != row { changed.insert(row.id) }
                newRows.append(row)
            }
        }
        turnGenerations = generations
        let trailing = CGFloat(ChatTranscriptBuilder.trailingGap(after: newRows.last))
        let wasEmpty = ids.isEmpty
        if disclosuresChanged {
            // A disclosure opened or closed: a card whose drawing it changes is laid out again
            // (a tool row opening becomes its SwiftUI view).
            for row in newRows where inline[row.id] == false {
                if folds[row.id] != fold(row) || natives[row.id] != eligible(row) { changed.insert(row.id) }
            }
        }
        let newIDs = newRows.map(\.id)
        if newIDs == ids, changed.isEmpty, tail.fixedHeight == trailing {
            loaded = true
            return
        }
        textView.preserveAnchor()
        let storage = contentStorage.textStorage!
        var lowestInsert = Int.max
        let sameIDs = newIDs == ids
        let edited = meter.begin()
        contentStorage.performEditingTransaction {
            if wasEmpty || !loaded {
                let all = NSMutableAttributedString()
                for row in newRows { all.append(rebuild(row)) }
                tail.fixedHeight = trailing
                all.append(tailString())
                storage.setAttributedString(all)
                lengths = newRows.map { rowLength($0.id) }
                ids = newIDs
            } else {
                var byID: [String: ChatRow] = [:]
                for row in newRows { byID[row.id] = row }
                if !sameIDs {
                    let difference = newIDs.difference(from: ids)
                    for change in difference.removals.reversed() {
                        guard case .remove(let offset, let id, _) = change else { continue }
                        recomputeStarts()
                        storage.deleteCharacters(in: NSRange(location: starts[offset], length: lengths[offset]))
                        ids.remove(at: offset)
                        lengths.remove(at: offset)
                        forget(id)
                    }
                    for change in difference.insertions {
                        guard case .insert(let offset, let id, _) = change, let row = byID[id] else { continue }
                        lowestInsert = min(lowestInsert, offset)
                        recomputeStarts()
                        let location = offset < starts.count ? starts[offset] : totalLength
                        let text = rebuild(row)
                        storage.insert(text, at: location)
                        ids.insert(id, at: offset)
                        lengths.insert(text.length, at: offset)
                        changed.remove(id)
                    }
                }
                // Changed rows, last first: a row's replacement moves only the rows after it, so
                // the starts of the ones still to replace hold (one pass over the starts, not one
                // per row: a streamed token in a long chat changes one row).
                recomputeStarts()
                let positions = sameIDs ? changed.compactMap { index[$0] } : ids.indices.filter { changed.contains(ids[$0]) }
                for position in positions.sorted(by: >) {
                    guard let row = byID[ids[position]] else { continue }
                    let text = rebuild(row)
                    storage.replaceCharacters(in: NSRange(location: starts[position], length: lengths[position]), with: text)
                    lengths[position] = text.length
                    rowsReplaced += 1
                }
                if tail.fixedHeight != trailing {
                    tail.fixedHeight = trailing
                    storage.replaceCharacters(in: NSRange(location: lengths.reduce(0, +), length: 1), with: tailString())
                }
            }
        }
        meter.end("reload.edit", edited)
        recomputeStarts()
        if !sameIDs || index.count != ids.count {
            index = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        }
        let firstLoad = !loaded
        settledFrom = nil
        loaded = true
        let laid = meter.begin()
        defer { meter.end("reload.layout", laid) }
        if firstLoad || surface.following { layOutTail() }
        // Older rows landed above a reader: they are laid out now, so the reader's row is put
        // back against their real heights, not TextKit's estimate of a 1 pt line per card.
        if !firstLoad, let held = textView.heldAnchorRowID, let at = index[held], lowestInsert < at {
            layOutAbove(row: held)
        }
        textView.setNeedsLayout()
        textView.layoutIfNeeded()
        didChange()
        spillIfResting()
        prepareCards()
        if store.hasEarlierHistory, !store.isLoadingEarlier {
            Task { @MainActor [weak self] in self?.readAheadIfNear() }
        }
    }

    /// The characters of every row, then the tail's (one attachment, no newline).
    private var totalLength: Int { lengths.reduce(0, +) }

    private func recomputeStarts() {
        starts.removeAll(keepingCapacity: true)
        var at = 0
        for length in lengths {
            starts.append(at)
            at += length
        }
    }

    private var lastBuiltLength: [String: Int] = [:]

    private func rowLength(_ id: String) -> Int { lastBuiltLength[id] ?? 0 }

    private func forget(_ id: String) {
        if let view = attachments[id]?.rowView { recycle(view) }
        rows[id] = nil
        inline[id] = nil
        folds[id] = nil
        natives[id] = nil
        attachments[id] = nil
        lastBuiltLength[id] = nil
    }

    private func tailString() -> NSAttributedString {
        let string = NSMutableAttributedString(string: "\u{FFFC}", attributes: [.attachment: tail, .font: EngineDAttachment.font])
        return string
    }

    /// The row's characters now, its bookkeeping updated.
    private func rebuild(_ row: ChatRow) -> NSAttributedString {
        if rows[row.id] != row { revisions.bump(row.id) }
        rows[row.id] = row
        let text: NSAttributedString
        if let inlineText = inlineText(row) {
            inline[row.id] = true
            if let view = attachments[row.id]?.rowView { recycle(view) }
            attachments[row.id] = nil
            text = inlineText
        } else {
            inline[row.id] = false
            let attachment = attachments[row.id] ?? EngineDAttachment(rowID: row.id, document: self)
            attachments[row.id] = attachment
            attachment.measured = nil
            folds[row.id] = fold(row)
            natives[row.id] = eligible(row)
            if let view = attachment.rowView { render(view, row: row, attachment: attachment) }
            text = attachmentText(attachment, gap: row.gap)
        }
        lastBuiltLength[row.id] = text.length
        return text
    }

    // MARK: Rows as text

    private var styles: NativeTextStyles { NativeTextStyles(category: category) }

    /// Answer text drawn as document text: a paragraph, heading, quote or list with no math. Nil:
    /// the row is a card.
    private func inlineText(_ row: ChatRow) -> NSAttributedString? {
        guard case .block(_, let block) = row.kind else { return nil }
        let styles = styles
        let body = styles.font(.body)
        let gap = CGFloat(row.gap)
        switch block.kind {
        case .paragraph(let source):
            guard !ChatInlineText.needsWeb(source) else { return nil }
            return paragraph(source, font: body, color: .label, spacingBefore: gap)
        case .heading(let level, let source):
            guard !ChatInlineText.needsWeb(source) else { return nil }
            let font: UIFont = level == 1 ? styles.font(.title3, weight: .bold)
                : level == 2 ? styles.font(.headline) : styles.font(.subheadline, weight: .bold)
            return paragraph(source, font: font, color: .label, spacingBefore: gap + (level <= 2 ? 6 : 2), header: true)
        case .quote(let source):
            guard !ChatInlineText.needsWeb(source) else { return nil }
            return paragraph(source, font: body, color: .secondaryLabel, spacingBefore: gap, indent: 15)
        case .list(let list):
            guard !list.items.contains(where: { ChatInlineText.needsWeb($0.text) }) else { return nil }
            let out = NSMutableAttributedString()
            for (position, item) in list.items.enumerated() {
                let marker: String = if let checked = item.checked { checked ? "\u{2611}\u{FE0E}" : "\u{2610}" }
                    else if let ordinal = item.ordinal { "\(ordinal)." } else { "\u{2022}" }
                let lead = CGFloat(item.depth) * 20 + 4
                let markerWidth = max(14, ceil((marker as NSString).size(withAttributes: [.font: body]).width))
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 5
                style.paragraphSpacingBefore = position == 0 ? gap : 8
                style.tabStops = [NSTextTab(textAlignment: .right, location: lead + markerWidth),
                                  NSTextTab(textAlignment: .left, location: lead + markerWidth + 8)]
                style.headIndent = lead + markerWidth + 8
                let line = NSMutableAttributedString(string: "\t" + marker + "\t",
                                                     attributes: [.font: body, .foregroundColor: UIColor.secondaryLabel, .paragraphStyle: style])
                line.append(Self.inline(item.text, font: body, color: .label, style: style))
                line.append(NSAttributedString(string: "\n", attributes: [.font: body, .paragraphStyle: style]))
                out.append(line)
            }
            return out
        case .code, .table, .math, .rule:
            return nil
        }
    }

    private func paragraph(_ source: String, font: UIFont, color: UIColor, spacingBefore: CGFloat,
                           indent: CGFloat = 0, header: Bool = false) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5
        style.paragraphSpacingBefore = spacingBefore
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        let text = NSMutableAttributedString(attributedString: Self.inline(source, font: font, color: color, style: style))
        if header { text.addAttribute(.accessibilityTextHeadingLevel, value: 1, range: NSRange(location: 0, length: text.length)) }
        text.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: style]))
        return text
    }

    /// Inline markdown (`ChatInlineText`'s look) as one paragraph: its line breaks are line
    /// separators, and its links are the text view's links.
    private static func inline(_ source: String, font: UIFont, color: UIColor, style: NSParagraphStyle) -> NSAttributedString {
        let made = NSMutableAttributedString(attributedString: ChatInlineText.make(source, font: font, color: color, paragraph: style))
        made.mutableString.replaceOccurrences(of: "\n", with: "\u{2028}", options: [], range: NSRange(location: 0, length: made.length))
        made.enumerateAttribute(NativeMarkdownLayout.linkKey, in: NSRange(location: 0, length: made.length)) { value, range, _ in
            if let url = value as? URL { made.addAttribute(.link, value: url, range: range) }
        }
        return made
    }

    private func attachmentText(_ attachment: EngineDAttachment, gap: Double) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = CGFloat(gap)
        let text = NSMutableAttributedString(string: "\u{FFFC}", attributes: [.attachment: attachment, .font: EngineDAttachment.font, .paragraphStyle: style])
        text.append(NSAttributedString(string: "\n", attributes: [.font: EngineDAttachment.font, .paragraphStyle: style]))
        return text
    }

    // MARK: Cards

    /// A card's height at `width` (TextKit asks while it lays the card's paragraph out).
    func height(of attachment: EngineDAttachment, width: CGFloat) -> CGFloat {
        guard let row = rows[attachment.rowID] else { return 1 }
        let height: CGFloat
        let began = meter.begin()
        if let native = nativeLayout(row) {
            height = native.height
            meter.end("measure.native", began)
        } else if let view = attachment.rowView, !view.isNative, view.bounds.width == width, view.bounds.height > 1,
                  let shown = attachment.measured?.height {
            height = shown
        } else {
            measuringHost.rootView = AnyView(ChatRowTop { ChatRowView(row: row, context: self.context) })
            height = ceil(measuringHost.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            meter.end("measure.hosted", began)
        }
        attachment.measured = (width, max(1, height))
        return max(1, height)
    }

    /// The card's view while it is drawn (nil: a text row, or a card off screen).
    func cardView(for id: String) -> EngineDRowView? { attachments[id]?.rowView }

    /// Whether the row is a card (an attachment) rather than document text.
    func isCard(_ id: String) -> Bool { inline[id] == false }

    /// The card's view: its own while it is near what shows, else a spare one of its kind drawn
    /// again for it, else a new one.
    func view(for attachment: EngineDAttachment) -> EngineDRowView {
        if let view = attachment.rowView { return view }
        let native = natives[attachment.rowID] == true
        let view: EngineDRowView
        if let spare = native ? spareNative.popLast() : spareHosted.popLast() {
            view = spare
            meter.count("cardsReused")
        } else {
            view = EngineDRowView(frame: .zero)
            meter.count("cardsMade")
        }
        view.attachment = attachment
        attachment.rowView = view
        if let row = rows[attachment.rowID] { render(view, row: row, attachment: attachment) }
        return view
    }

    /// Card views taken out of the text view, kept to draw the next cards that show: a fling
    /// through a long chat draws with a few screens of views, not one per card it passes.
    private var spareNative: [EngineDRowView] = []
    private var spareHosted: [EngineDRowView] = []
    private static let spareLimit = 32

    /// Takes the card's view out and keeps it as a spare (its attachment draws with another when it
    /// shows again; its height stays measured).
    private func recycle(_ view: EngineDRowView) {
        view.removeFromSuperview()
        placedViews[ObjectIdentifier(view)] = nil
        if let attachment = view.attachment, attachment.rowView === view { attachment.rowView = nil }
        view.attachment = nil
        view.onResize = nil
        if view.isNative {
            if spareNative.count < Self.spareLimit { spareNative.append(view) }
        } else if spareHosted.count < Self.spareLimit {
            spareHosted.append(view)
        }
    }

    /// Lays out the fragments in `rect` (content coordinates) for real, top to bottom, so the cards
    /// there have frames this pass (TextKit's own viewport layout covers only what shows).
    func layOut(around rect: CGRect) {
        let began = meter.begin()
        defer { meter.end("layOutAround", began) }
        let inset = textView.textContainerInset
        guard let start = layoutManager.textLayoutFragment(for: CGPoint(x: 1, y: max(0, rect.minY - inset.top)))?.rangeInElement.location
            ?? layoutManager.textViewportLayoutController.viewportRange?.location else { return }
        _ = layoutManager.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            fragment.layoutFragmentFrame.minY + inset.top <= rect.maxY
        }
    }

    /// Puts each card laid out in `rect` (content coordinates) at its attachment's frame in the text
    /// view, after every layout pass. A card view not placed in this pass (its paragraph moved away,
    /// or is not laid out) is taken out and kept as a spare (`recycle`): a view is never left where an
    /// earlier pass put it, over rows that moved in since. Card views sit under the text view's own
    /// text (nothing overlaps: a card's paragraph is its attachment alone).
    func placeCards(in rect: CGRect) {
        let began = meter.begin()
        defer { meter.end("placeCards", began) }
        let inset = textView.textContainerInset
        let margin = EngineDTextView.margin
        var placed: Set<ObjectIdentifier> = []
        let start = layoutManager.textLayoutFragment(for: CGPoint(x: 1, y: max(0, rect.minY - inset.top)))?.rangeInElement.location
            ?? layoutManager.textViewportLayoutController.viewportRange?.location
        if let start {
            _ = layoutManager.enumerateTextLayoutFragments(from: start, options: []) { fragment in
                let frame = fragment.layoutFragmentFrame.offsetBy(dx: margin, dy: inset.top)
                guard frame.minY <= rect.maxY else { return false }
                guard fragment.state == .layoutAvailable, frame.maxY >= rect.minY,
                      let id = self.rowID(at: fragment.rangeInElement.location), let attachment = self.attachments[id],
                      let range = self.textRange(of: id) else { return true }
                let local = fragment.frameForTextAttachment(at: range.location)
                guard local.height > 0 else { return true }
                let view = self.view(for: attachment)
                let target = CGRect(x: frame.minX, y: frame.minY + local.minY,
                                    width: self.layouts.environment?.width ?? local.width, height: local.height)
                if view.superview !== self.textView {
                    self.textView.insertSubview(view, at: 0)
                    self.meter.count("cardsInserted")
                }
                if view.frame != target { view.frame = target }
                placed.insert(ObjectIdentifier(view))
                self.placedViews[ObjectIdentifier(view)] = view
                return true
            }
        }
        for (key, view) in placedViews where !placed.contains(key) {
            if view.superview !== textView {
                placedViews[key] = nil
            } else {
                recycle(view)
            }
        }
    }

    private func render(_ view: EngineDRowView, row: ChatRow, attachment: EngineDAttachment) {
        if let native = nativeLayout(row), let width = layouts.environment?.width {
            view.showNative(native, actions: actions(for: row), width: width)
        } else {
            view.showHosted(row, context: context)
            view.onResize = { [weak self, weak attachment] height in
                guard let self, let attachment else { return }
                self.cardResized(attachment, height: height)
            }
        }
    }

    /// A SwiftUI card drew at a height it was not laid out at (its own state changed: an image
    /// loaded, a question's field grew): its paragraph is laid out again, the reader's row kept.
    private func cardResized(_ attachment: EngineDAttachment, height: CGFloat) {
        guard let range = textRange(of: attachment.rowID) else { return }
        let width = attachment.measured?.width ?? layouts.environment?.width ?? 1
        if let measured = attachment.measured, abs(measured.height - height) < 0.5 { return }
        textView.preserveAnchor()
        attachment.measured = (width, height)
        layoutManager.invalidateLayout(for: range)
        textView.setNeedsLayout()
        textView.layoutIfNeeded()
        didChange()
    }

    private func nativeLayout(_ row: ChatRow) -> ChatNativeLayout? {
        guard eligible(row), layouts.environment != nil else { return nil }
        return layouts.makeNow(row, revision: revisions[row.id] ?? 0, expanded: expanded(row))
    }

    /// Cards not laid out yet are laid out off the main thread, so the first time they show costs a lookup.
    private func prepareCards() {
        var jobs: [ChatNativeLayouts.Job] = []
        for (id, attachment) in attachments where attachment.measured == nil {
            guard let row = rows[id], eligible(row) else { continue }
            let revision = revisions[id] ?? 0
            let open = expanded(row)
            guard !layouts.has(id, revision: revision, expanded: open) else { continue }
            jobs.append(ChatNativeLayouts.Job(id: id, revision: revision, kind: row.kind, expanded: open))
        }
        guard !jobs.isEmpty else { return }
        layouts.prepare(jobs, urgent: false) { _ in }
    }

    private func actions(for row: ChatRow) -> ChatNativeActions {
        let context = context
        var actions = ChatNativeActions()
        actions.openLink = { url in context.open(url) }
        if case .block(let messageID, _) = row.kind { actions.message = { context.messageText(messageID) } }
        let id = row.id
        actions.showAll = { [weak self] in self?.showAll(id) }
        ChatNativeRowActions.configure(&actions, row: row, context: context)
        return actions
    }

    private func showAll(_ id: String) {
        surface.disclosures.set("code-\(id)", true)
        guard let row = rows[id], let position = index[id] else { return }
        textView.preserveAnchor()
        contentStorage.performEditingTransaction {
            recomputeStarts()
            let text = rebuild(row)
            contentStorage.textStorage!.replaceCharacters(in: NSRange(location: starts[position], length: lengths[position]), with: text)
            lengths[position] = text.length
        }
        recomputeStarts()
        textView.setNeedsLayout()
        textView.layoutIfNeeded()
        didChange()
    }

    func expanded(_ row: ChatRow) -> Bool {
        switch row.kind {
        case .edit(let call, _): return surface.disclosures.isOpen("diff-\(call.id)") ?? false
        default: return surface.disclosures.isOpen("code-\(row.id)") ?? false
        }
    }

    func eligible(_ row: ChatRow) -> Bool {
        let disclosures = surface.disclosures
        return ChatNativeEligibility.drawsNatively(row, accessibilitySize: category.isAccessibilityCategory, wrapCode: wrapCode,
                                                   isOpen: { disclosures.isOpen($0) }, isSettling: { disclosures.isSettling($0) })
    }

    private func fold(_ row: ChatRow) -> Int {
        let disclosures = surface.disclosures
        var hasher = Hasher()
        switch row.kind {
        case .tool(let call):
            hasher.combine(disclosures.isOpen("tool-\(call.id)"))
        case .toolGroup(let calls, _):
            hasher.combine(disclosures.isOpen("group-\(calls.first?.id ?? "")"))
            for call in calls { hasher.combine(disclosures.isOpen("tool-\(call.id)")) }
        case .thought:
            hasher.combine(disclosures.isOpen("thought-\(row.id)"))
        case .edit(let call, _):
            hasher.combine(disclosures.isOpen("diff-\(call.id)"))
            hasher.combine(disclosures.isOpen("tool-\(call.id)"))
        default:
            hasher.combine(disclosures.isOpen("code-\(row.id)"))
        }
        return hasher.finalize()
    }

    // MARK: Geometry

    /// The document range of the row (nil: not in the document).
    func textRange(of id: String) -> NSTextRange? {
        guard let position = index[id], position < starts.count else { return nil }
        let documentStart = contentStorage.documentRange.location
        guard let start = contentStorage.location(documentStart, offsetBy: starts[position]),
              let end = contentStorage.location(start, offsetBy: lengths[position]) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    /// The row at a document location.
    func rowID(at location: any NSTextLocation) -> String? {
        let offset = contentStorage.offset(from: contentStorage.documentRange.location, to: location)
        var low = 0, high = starts.count - 1, found = -1
        while low <= high {
            let mid = (low + high) / 2
            if starts[mid] <= offset { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        guard found >= 0, found < ids.count, offset < starts[found] + lengths[found] else { return nil }
        return ids[found]
    }

    /// The row's frame in the text view's content (its first and last paragraphs' fragments).
    func frame(of id: String) -> CGRect? {
        guard let range = textRange(of: id) else { return nil }
        var frame: CGRect?
        _ = layoutManager.enumerateTextLayoutFragments(from: range.location, options: [.ensuresLayout]) { fragment in
            guard fragment.rangeInElement.location.compare(range.endLocation) == .orderedAscending else { return false }
            let rect = fragment.layoutFragmentFrame
            frame = frame.map { $0.union(rect) } ?? rect
            return true
        }
        let inset = textView.textContainerInset
        return frame.map { CGRect(x: 0, y: $0.minY + inset.top, width: textView.bounds.width, height: $0.height) }
    }

    /// The row's top in the content (no layout of anything else: its own paragraph only).
    func top(of id: String) -> CGFloat? {
        guard let range = textRange(of: id), let fragment = layoutManager.textLayoutFragment(for: range.location) else { return nil }
        return fragment.layoutFragmentFrame.minY + textView.textContainerInset.top
    }

    /// Rows laid out in `rect` (content coordinates), top first, with their frames.
    func laidOutRows(in rect: CGRect) -> [(id: String, frame: CGRect)] {
        let inset = textView.textContainerInset
        let start = layoutManager.textLayoutFragment(for: CGPoint(x: 1, y: max(0, rect.minY - inset.top)))?.rangeInElement.location
            ?? layoutManager.textViewportLayoutController.viewportRange?.location
        guard let start else { return [] }
        var out: [(id: String, frame: CGRect)] = []
        _ = layoutManager.enumerateTextLayoutFragments(from: start, options: []) { fragment in
            let rect0 = fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: inset.top)
            guard rect0.minY <= rect.maxY else { return false }
            guard let id = rowID(at: fragment.rangeInElement.location) else { return true }
            let full = CGRect(x: 0, y: rect0.minY, width: textView.bounds.width, height: rect0.height)
            if let last = out.last, last.id == id {
                out[out.count - 1].frame = last.frame.union(full)
            } else {
                out.append((id, full))
            }
            return true
        }
        return out
    }

    /// The reader's anchor: the first row whose bottom is below `visibleTop` (content coordinates).
    func anchor(visibleTop: CGFloat) -> EngineDAnchor? {
        guard let first = laidOutRows(in: CGRect(x: 0, y: visibleTop, width: 1, height: 1)).first(where: { $0.frame.maxY > visibleTop }) else { return nil }
        return EngineDAnchor(rowID: first.id, offset: first.frame.minY - visibleTop)
    }

    /// Lays out the newest rows for real, from the end up, until two screens are laid out. TextKit
    /// estimates a paragraph it has not laid out from its font, and a card's paragraph has a 1 pt
    /// font, so unlaid cards at the end would count about a point each: the content would end short
    /// of the newest row and the bottom a follower is pinned to would be wrong. Only what can show
    /// from the bottom is laid out (a fixed count of rows measured long cards that never show).
    func layOutTail(screens: CGFloat = 2) {
        guard !ids.isEmpty else { return }
        let want = max(textView.bounds.height, 600) * screens
        var height: CGFloat = 0
        _ = layoutManager.enumerateTextLayoutFragments(from: contentStorage.documentRange.endLocation, options: [.reverse, .ensuresLayout]) { fragment in
            height += fragment.layoutFragmentFrame.height
            return height < want
        }
    }

    /// Lays out everything above the row (its own paragraph's start).
    func layOutAbove(row id: String) {
        guard let range = textRange(of: id),
              let above = NSTextRange(location: contentStorage.documentRange.location, end: range.location) else { return }
        layoutManager.ensureLayout(for: above)
    }

    /// Lays out the document above `location` in small steps while the reader rests, so the
    /// content's height is the rows' own and not TextKit's estimate (`settle`).
    func layOutAbove(limit: Int) -> Bool {
        guard let viewport = layoutManager.textViewportLayoutController.viewportRange else { return false }
        var laidOut = 0
        var unlaid: (any NSTextLocation)?
        _ = layoutManager.enumerateTextLayoutFragments(from: viewport.location, options: [.reverse]) { fragment in
            if fragment.state != .layoutAvailable { unlaid = fragment.rangeInElement.location; laidOut += 1 }
            return laidOut < limit
        }
        guard let unlaid else { return false }
        // Only upward: a step that finds nothing above the last one it laid out has nothing left
        // to do (TextKit can drop layout it made far from the viewport; that is not chased).
        let offset = contentStorage.offset(from: contentStorage.documentRange.location, to: unlaid)
        if let settled = settledFrom, offset >= settled { return false }
        settledFrom = offset
        layoutManager.ensureLayout(for: NSTextRange(location: unlaid, end: viewport.location) ?? NSTextRange(location: unlaid))
        return offset > 0
    }

    /// Where the last settling step began laying out (characters from the start); reset by an edit.
    private var settledFrom: Int?

    // MARK: Text of rows

    /// A row's text for VoiceOver and Copy: the answer block's text, the prompt, a card's own text.
    func plainText(of id: String) -> String {
        guard let row = rows[id] else { return "" }
        if inline[id] == true, let position = index[id] {
            let range = NSRange(location: starts[position], length: lengths[position])
            return (contentStorage.textStorage!.string as NSString).substring(with: range)
                .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\t", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch row.kind {
        case .prompt(let text, _, _, _): return text
        case .block(_, let block):
            if case .code(_, let code, _) = block.kind { return code }
            return context.messageText(messageID(of: row) ?? "")
        case .tool(let call): return call.title
        case .thought(let text, _): return text
        default: return ""
        }
    }

    func messageID(of row: ChatRow) -> String? {
        if case .block(let id, _) = row.kind { return id }
        return nil
    }

    /// The selection as text, each card as its own text.
    func copyText(in range: NSRange) -> String {
        let storage = contentStorage.textStorage!
        var out = ""
        storage.enumerateAttribute(.attachment, in: range) { value, run, _ in
            if let attachment = value as? EngineDAttachment {
                if attachment.rowID != EngineDAttachment.tailID {
                    let text = plainText(of: attachment.rowID)
                    if !text.isEmpty { out += text + "\n" }
                }
            } else {
                out += (storage.string as NSString).substring(with: run).replacingOccurrences(of: "\u{2028}", with: "\n")
            }
        }
        return out.replacingOccurrences(of: "\t", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: History and memory

    /// Older history is read ahead as the reader nears the top (the store's own measure).
    func readAheadIfNear() {
        guard loaded, !surface.holdsTranscript, store.hasEarlierHistory, !store.isLoadingEarlier else { return }
        let screensAbove = textView.pagedScreensToEdge(.up)
        guard screensAbove.isFinite else { return }
        store.readAhead(screensAbove: screensAbove)
    }

    func spillIfResting() {
        guard surface.following, !surface.holdsTranscript, !textView.isTracking,
              store.turns.count > AgentChatStore.windowTrigger else { return }
        store.spillOlder(keeping: AgentChatStore.windowKeep)
    }

    private func relieveMemoryPressure() {
        var reading: String?
        if !surface.following, let anchor = anchor(visibleTop: textView.contentOffset.y + textView.adjustedContentInset.top) {
            reading = rows[anchor.rowID]?.turnID
        }
        store.spillOlder(keeping: AgentChatStore.pressureKeep, protecting: reading)
    }

    /// The row the store's turn `turnID` opens with (its prompt), for Previous/Next Turn.
    func promptRowID(turn turnID: String) -> String { "u-\(turnID)" }

    func turn(of id: String) -> AgentTurn? {
        guard let turnID = rows[id]?.turnID else { return nil }
        return store.turns.last { $0.id == turnID }
    }
}
#endif
