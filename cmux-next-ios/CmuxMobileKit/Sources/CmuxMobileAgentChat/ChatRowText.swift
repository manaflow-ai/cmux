#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import QuartzCore
import UIKit

/// How a native transcript row puts its text on screen (`devswitch.chat.rowText`).
///
/// A native row's text is laid out off the main thread for its height (`ChatNativeLayout`), and
/// then typeset and drawn again by a `UILabel` when the row shows, inside the frame's commit: the
/// label measures the text for its place, draws it, and its layer's backing store is made (and,
/// on a layer that draws asynchronously, waited for) there. None of it is in the list's counters.
/// `picture` draws each text run off the main thread before its row shows, from the text and the
/// frame its layout made, and the label shows that picture: the commit only hands it over.
enum ChatRowText {
    static let switchName = "chat.rowText"

    enum Mode: String {
        case label, sync, picture
    }

    /// Every build runs `label` unless the switch says otherwise; only developer builds (Debug,
    /// Demo) have the switch.
    static var mode: Mode {
        UserDefaults.standard.string(forKey: DevSwitches.key(switchName)).flatMap(Mode.init(rawValue:)) ?? .label
    }

    /// A label for a native row's text, made for the mode in force (a cell keeps the labels it made).
    @MainActor
    static func makeLabel() -> UILabel {
        switch mode {
        case .label, .sync:
            #if DEBUG
            let label: UILabel = ChatRowCost.isEnabled ? ChatTimedLabel() : UILabel()
            #else
            let label = UILabel()
            #endif
            // Text is drawn on a background thread at commit, as the Feed's rows do.
            if mode == .label { label.layer.drawsAsynchronously = true }
            return label
        case .picture:
            return ChatPictureLabel()
        }
    }

    /// The largest picture drawn ahead for one text run, in pixels (about three screens of text at
    /// 3x), and the largest a label draws on the spot: a taller run shows that much of itself.
    static let pictureLimit = 9_000_000
    static let spotLimit = 16_000_000

    /// What a picture's colors depend on: light or dark, the contrast setting, the elevation.
    static func look(_ traits: UITraitCollection) -> Int {
        traits.userInterfaceStyle.rawValue | traits.accessibilityContrast.rawValue << 4 | traits.userInterfaceLevel.rawValue << 8
    }

    /// Where a `UILabel` `labelHeight` tall puts the top of text `textHeight` tall (`ChatTextProbe` found the
    /// rule, 2026-12-11). Its text box starts a whole pixel down: half of what the label has over the text's
    /// height in whole pixels, rounded up. In the box the last line's baseline sits on a whole pixel, and the
    /// lines above keep their own advance from it. So the block is not centered to a fraction of a pixel: drawn
    /// from a centered top, some lines of a paragraph landed a pixel above or below the label's.
    static func labelTop(_ text: NSAttributedString, width: CGFloat, textHeight: CGFloat, labelHeight: CGFloat, scale: CGFloat) -> CGFloat {
        let over = (labelHeight * scale).rounded() - (textHeight * scale - 0.001).rounded(.up)
        let box = max(0, (over / 2 - 0.001).rounded(.up))
        guard let baseline = lastBaseline(text, width: width, textHeight: textHeight) else { return box / scale }
        let inBox = baseline * scale
        // A twentieth of a pixel short of the whole pixel: from there the drawing rounds every baseline the label's way.
        return (box + inBox.rounded() - inBox - 0.05) / scale
    }

    /// The last line's baseline below the top of `text` laid out `width` wide (nil: no line).
    static func lastBaseline(_ text: NSAttributedString, width: CGFloat, textHeight: CGFloat) -> CGFloat? {
        // One descent throughout and plain line heights: the block ends the last line's descent below its baseline.
        var descent: CGFloat?
        var plain = !text.string.hasSuffix("\n")
        if plain {
            text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, _, stop in
                let style = attributes[.paragraphStyle] as? NSParagraphStyle
                let fixedLines = style.map { $0.minimumLineHeight != 0 || $0.maximumLineHeight != 0 || $0.lineHeightMultiple != 0 } ?? false
                guard let font = attributes[.font] as? UIFont, !fixedLines, attributes[.attachment] == nil, attributes[.baselineOffset] == nil else {
                    plain = false
                    stop.pointee = true
                    return
                }
                let own = -font.descender
                if let known = descent, abs(known - own) > 0.01 {
                    plain = false
                    stop.pointee = true
                    return
                }
                descent = own
            }
        }
        if plain, let descent { return textHeight - descent }
        // Fonts of more than one descent, or lines of a set height: laid out once more to read the last line's baseline.
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.usesFontLeading = false
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let glyphs = manager.glyphRange(for: container)
        guard glyphs.length > 0 else { return nil }
        var line = NSRange()
        let rect = manager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: &line)
        return rect.minY + manager.location(forGlyphAt: line.location).y
    }

    /// `text` as a `UILabel` `labelHeight` tall with no line limit draws it, the top `size` of it:
    /// lines at their glyphs' own heights (no font leading), the block where the label puts it
    /// (`labelTop`), text without a color or a font in the label's own. Any thread.
    static func draw(_ text: NSAttributedString, size: CGSize, labelHeight: CGFloat, scale: CGFloat, traits: UITraitCollection,
                     top fixed: CGFloat? = nil, options: NSStringDrawingOptions = [.usesLineFragmentOrigin],
                     rectHeight: CGFloat? = nil, context: NSStringDrawingContext? = nil) -> ChatTextPicture? {
        guard text.length > 0, size.width >= 1, size.height >= 1 else { return nil }
        var text = text
        var bare = false
        let all = NSRange(location: 0, length: text.length)
        text.enumerateAttributes(in: all) { attributes, _, stop in
            if attributes[.foregroundColor] == nil || attributes[.font] == nil {
                bare = true
                stop.pointee = true
            }
        }
        if bare {
            let filled = NSMutableAttributedString(attributedString: text)
            filled.enumerateAttributes(in: all) { attributes, range, _ in
                if attributes[.foregroundColor] == nil { filled.addAttribute(.foregroundColor, value: UIColor.label, range: range) }
                if attributes[.font] == nil { filled.addAttribute(.font, value: UIFont.systemFont(ofSize: 17), range: range) }
            }
            text = filled
        }
        let format = UIGraphicsImageRendererFormat(for: traits)
        format.scale = scale
        format.opaque = false
        format.preferredRange = .standard
        var image: CGImage?
        traits.performAsCurrent {
            image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                let bounds = text.boundingRect(with: CGSize(width: size.width, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin], context: nil)
                let top = fixed ?? labelTop(text, width: size.width, textHeight: bounds.height, labelHeight: labelHeight, scale: scale)
                let bounded = options.contains(.truncatesLastVisibleLine)
                text.draw(with: CGRect(x: 0, y: top, width: size.width,
                                       height: rectHeight ?? (bounded ? labelHeight - top : max(labelHeight - top, bounds.height) + 4)),
                          options: options, context: context)
            }.cgImage
        }
        guard let image else { return nil }
        return ChatTextPicture(contents: image, width: image.width, height: image.height, look: look(traits))
    }
}

/// Picture mode's own counters (developer builds): summed, and posted once a run-loop turn, since a
/// post per label would cost more than the label's hand-over does.
@MainActor
enum ChatTextCounts {
    #if DEBUG
    private static var pending: [String: Double] = [:]
    private static var scheduled = false
    #endif

    /// The calling thread's own CPU time, in ms (what a loaded host cannot add to).
    nonisolated static func cpuMs() -> Double {
        #if DEBUG
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) * 1000 + Double(time.tv_nsec) / 1e6
        #else
        return 0
        #endif
    }

    static func add(_ name: String, _ by: Double = 1) {
        #if DEBUG
        pending[name, default: 0] += by
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { MainActor.assumeIsolated { flush() } }
        #endif
    }

    /// Posts what was counted so far (the bench asks at each frame's end, so a frame's counts are its own).
    static func flush() {
        #if DEBUG
        scheduled = false
        guard !pending.isEmpty else { return }
        let all = pending
        pending = [:]
        for (name, by) in all { ChatPerfSignal.count(name, by) }
        #endif
    }
}

/// One text run drawn: what a layer shows, its size in pixels and the look it was drawn for.
struct ChatTextPicture: @unchecked Sendable {
    let contents: CGImage
    let width: Int
    let height: Int
    let look: Int

    var bytes: Int { contents.bytesPerRow * height }

    /// Drawn for a label of `size` with this look.
    func fits(_ size: CGSize, scale: CGFloat, look: Int) -> Bool {
        look == self.look && abs(CGFloat(width) - size.width * scale) < 1.01 && abs(CGFloat(height) - size.height * scale) < 1.01
    }
}

/// A native row's text shown from a picture drawn ahead (`ChatRowPictures`). The label keeps its
/// text and frame, so selection, links and VoiceOver read it as they read any label; only its
/// drawing differs: UIKit makes no backing store for it and never calls its `draw(_:)`. With no
/// picture (the row showed before its picture was ready, the run is over the limit, the look
/// changed) it draws the same picture on the spot, so a row is never blank.
@MainActor
final class ChatPictureLabel: UILabel {
    #if DEBUG
    private let liveToken = LiveCount.Token("ChatPictureLabel")
    #endif
    /// The picture, on its own layer: its frame is the picture's, whatever layers the label keeps.
    private let shown = CALayer()
    private var ref: ChatRowPictures.Ref?
    private var index = 0
    /// What `shown` holds: the text and size it was drawn for (nil: nothing).
    private var shownText: NSAttributedString?
    private var shownPicture: CGImage?
    private var shownSize = CGSize.zero
    private var shownLook = -1
    #if DEBUG
    private var costKind = "?"
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        shown.anchorPoint = .zero
        shown.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer.addSublayer(shown)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, UITraitUserInterfaceLevel.self]) { (label: ChatPictureLabel, _: UITraitCollection) in
            label.layer.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Where the picture of the text this label was just given comes from: its row's pictures, and
    /// which of them (nil: none are drawn ahead for it).
    func take(_ ref: ChatRowPictures.Ref?, _ index: Int) {
        self.ref = ref
        self.index = index
        #if DEBUG
        costKind = ChatRowCost.current
        #endif
        layer.setNeedsDisplay()
    }

    override var isHidden: Bool {
        didSet {
            // A label its row does not use keeps no picture.
            guard isHidden, !oldValue else { return }
            ref = nil
            show(nil, .zero)
            shownText = nil
        }
    }

    // The label's layers get nothing from UIKit: the picture goes on `shown`.
    override func display(_ layer: CALayer) {
        layer.contents = nil
        guard layer === self.layer else { return }
        let showBegan = ChatTextCounts.cpuMs()
        defer { ChatTextCounts.add("chat.textShowMs", ChatTextCounts.cpuMs() - showBegan) }
        let scale = max(traitCollection.displayScale, 1)
        let look = ChatRowText.look(traitCollection)
        let text = attributedText
        guard let text, text.length > 0, bounds.width >= 1, bounds.height >= 1 else {
            show(nil, .zero)
            shownText = nil
            return
        }
        #if DEBUG
        ChatTextProbe.check(self, text: text)
        #endif
        if let ref, let picture = ref.pictures.picture(ref.key, index), picture.fits(bounds.size, scale: scale, look: look) {
            if shownPicture !== picture.contents || shown.bounds.size != bounds.size { show(picture, bounds.size) }
            shownText = text
            shownSize = bounds.size
            shownLook = look
            ChatTextCounts.add("chat.textPicture")
            return
        }
        // Drawn on the spot before for this text, size and look: it stands.
        if shownPicture != nil, shownLook == look, shownSize == bounds.size, let shownText, shownText === text || shownText.isEqual(to: text) { return }
        let began = CACurrentMediaTime()
        #if DEBUG
        let cpu = ChatRowCost.cpuSeconds()
        #endif
        var size = bounds.size
        let most = (CGFloat(ChatRowText.spotLimit) / (size.width * scale * scale)).rounded(.down)
        if size.height > most { size.height = most }
        let picture = ChatRowText.draw(text, size: size, labelHeight: bounds.height, scale: scale, traits: traitCollection)
        show(picture, size)
        shownText = text
        shownSize = bounds.size
        shownLook = look
        ChatPerfSignal.count("chat.textSpot")
        ChatPerfSignal.count("chat.textSpotMs", (CACurrentMediaTime() - began) * 1000)
        // Why no picture was ready: over the limit, still on its way, never asked for, or drawn for another size.
        ChatPerfSignal.count("chat.textSpot" + (ref.map { $0.pictures.missing($0.key, index) } ?? "NoRow"))
        #if DEBUG
        // Drawn for a row the reader cannot see yet (a cell made ahead), or for one on screen.
        if let window, !window.bounds.intersects(convert(bounds, to: window)) { ChatPerfSignal.count("chat.textSpotOffScreen") }
        ChatRowCost.add(costKind, "draw", ChatRowCost.cpuSeconds() - cpu)
        #endif
    }

    private func show(_ picture: ChatTextPicture?, _ size: CGSize) {
        shownPicture = picture?.contents
        shown.contents = picture?.contents
        shown.frame = CGRect(origin: .zero, size: size)
    }
}

#if DEBUG
/// `CMUX_MOBILE_CHAT_ROWCOST=1`: a native row's label that reports what its drawing takes on the
/// main thread (UIKit calls it inside the frame's commit), by row kind.
@MainActor
final class ChatTimedLabel: UILabel {
    private var costKind = "?"

    override var attributedText: NSAttributedString? {
        didSet { costKind = ChatRowCost.current }
    }

    override func drawText(in rect: CGRect) {
        let cpu = ChatRowCost.cpuSeconds()
        super.drawText(in: rect)
        ChatRowCost.add(costKind, "draw", ChatRowCost.cpuSeconds() - cpu)
    }
}
#endif

#if DEBUG
/// `CMUX_MOBILE_CHAT_TEXT_PROBE=1`: how far `ChatRowText.draw` is from a `UILabel`'s own drawing,
/// per label the chat shows (the first 200): the label's text is drawn by a real `UILabel` into a
/// picture, and by `draw` at 17 places around the centered one (a quarter pixel apart) with three
/// sets of options; a line says where the two agree row for row. The scroll bench reports the lines.
@MainActor
enum ChatTextProbe {
    static let isEnabled = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_TEXT_PROBE"] == "1"
    private static var seen: Set<Int> = []
    private static var lines: [[String: Any]] = []

    static func take() -> [[String: Any]] {
        defer { lines = [] }
        return lines
    }

    static func check(_ label: UILabel, text: NSAttributedString) {
        guard isEnabled, seen.count < 200 else { return }
        let size = label.bounds.size, traits = label.traitCollection, scale = max(traits.displayScale, 1)
        guard size.width * size.height * scale * scale < 700_000 else { return }
        var hasher = Hasher()
        hasher.combine(text.string)
        hasher.combine(size.width)
        hasher.combine(size.height)
        guard seen.insert(hasher.finalize()).inserted else { return }
        let reference = UILabel()
        reference.numberOfLines = label.numberOfLines
        reference.lineBreakMode = label.lineBreakMode
        reference.lineBreakStrategy = label.lineBreakStrategy
        reference.attributedText = text
        reference.frame = CGRect(origin: .zero, size: size)
        let format = UIGraphicsImageRendererFormat(for: traits)
        format.scale = scale
        format.opaque = false
        format.preferredRange = .standard
        var want: CGImage?
        traits.performAsCurrent {
            want = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                reference.drawText(in: CGRect(origin: .zero, size: size))
            }.cgImage
        }
        guard let want, let wantData = want.dataProvider?.data else { return }
        let bounds = text.boundingRect(with: CGSize(width: size.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil)
        let center = max(0, size.height - bounds.height) / 2
        let textRect = reference.textRect(forBounds: reference.bounds, limitedToNumberOfLines: 0)
        var line: [String: Any] = ["text": String(text.string.prefix(28)), "chars": text.length, "w": Double(size.width), "H": Double(size.height),
                                   "h": Double(bounds.height), "center": Double(center), "textRectY": Double(textRect.minY),
                                   "textRectH": Double(textRect.height), "rows": want.height]
        // Where a top gives the label's own pixels, to a sixteenth of a pixel around the centered one.
        func differ(_ top: CGFloat, _ options: NSStringDrawingOptions = [.usesLineFragmentOrigin], rectHeight: CGFloat? = nil,
                    context: NSStringDrawingContext? = nil) -> (rows: Int, image: CGImage?) {
            guard let got = ChatRowText.draw(text, size: size, labelHeight: size.height, scale: scale, traits: traits, top: top, options: options,
                                             rectHeight: rectHeight, context: context),
                  let gotData = got.contents.dataProvider?.data else { return (-1, nil) }
            return (differingRows(wantData, gotData, bytesPerRow: want.bytesPerRow, otherBytesPerRow: got.contents.bytesPerRow,
                                  rows: min(want.height, got.height)), got.contents)
        }
        var exact: [Int] = []
        var best = (rows: Int.max, step: 0)
        for step in -24...24 {
            let rows = differ(center + CGFloat(step) / (16 * scale)).rows
            guard rows >= 0 else { continue }
            if rows == 0 { exact.append(step) }
            if rows < best.rows { best = (rows, step) }
        }
        line["sweep"] = ["exact": exact, "bestRows": best.rows == .max ? -1 : best.rows, "bestStep": best.step] as [String: Any]
        // Rules for the top, each in points: the text's own height or the label's (to the pixel above), as it is or to a pixel.
        let snug = (bounds.height * scale).rounded(.up) / scale
        func pixel(_ value: CGFloat, _ rule: FloatingPointRoundingRule) -> CGFloat { (value * scale).rounded(rule) / scale }
        let own = center, byLabel = max(0, size.height - snug) / 2
        let tops: [(String, CGFloat)] = [
            ("own", own), ("ownRound", pixel(own, .toNearestOrAwayFromZero)), ("ownFloor", pixel(own, .down)), ("ownCeil", pixel(own, .up)),
            ("label", byLabel), ("labelRound", pixel(byLabel, .toNearestOrAwayFromZero)), ("labelFloor", pixel(byLabel, .down)), ("labelCeil", pixel(byLabel, .up)),
        ]
        var rules: [String: Int] = [:]
        for (name, top) in tops {
            rules[name] = differ(top).rows
            rules[name + "Snug"] = differ(top, [.usesLineFragmentOrigin, .truncatesLastVisibleLine], rectHeight: snug).rows
            rules[name + "Ctx"] = differ(top, [.usesLineFragmentOrigin, .truncatesLastVisibleLine], rectHeight: snug, context: NSStringDrawingContext()).rows
        }
        // The same tops with TextKit's own drawing (a layout manager's glyphs; TextKit 2's layout fragments).
        func drawn(_ body: (CGContext) -> Void) -> Int {
            var image: CGImage?
            traits.performAsCurrent {
                image = UIGraphicsImageRenderer(size: size, format: format).image { body($0.cgContext) }.cgImage
            }
            guard let image, let data = image.dataProvider?.data else { return -1 }
            return differingRows(wantData, data, bytesPerRow: want.bytesPerRow, otherBytesPerRow: image.bytesPerRow, rows: min(want.height, image.height))
        }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = label.lineBreakMode
        manager.usesFontLeading = false
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let glyphs = manager.glyphRange(for: container)
        let used = manager.usedRect(for: container).height
        let content = NSTextContentStorage()
        content.textStorage = NSTextStorage(attributedString: text)
        let layout = NSTextLayoutManager()
        let second = NSTextContainer(size: CGSize(width: size.width, height: 0))
        second.lineFragmentPadding = 0
        layout.textContainer = second
        content.addTextLayoutManager(layout)
        layout.ensureLayout(for: layout.documentRange)
        var fragments: [NSTextLayoutFragment] = []
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
            fragments.append(fragment)
            return true
        }
        let usedSecond = layout.usageBoundsForTextContainer.height
        line["kit1H"] = Double(used)
        line["kit2H"] = Double(usedSecond)
        let kitTops: [(String, CGFloat)] = [
            ("own", own), ("label", byLabel), ("labelRound", pixel(byLabel, .toNearestOrAwayFromZero)), ("labelFloor", pixel(byLabel, .down)),
            ("kit1", max(0, size.height - used) / 2), ("kit1Round", pixel(max(0, size.height - used) / 2, .toNearestOrAwayFromZero)),
            ("kit2", max(0, size.height - usedSecond) / 2), ("kit2Round", pixel(max(0, size.height - usedSecond) / 2, .toNearestOrAwayFromZero)),
            ("kit2Floor", pixel(max(0, size.height - usedSecond) / 2, .down)),
        ]
        for (name, top) in kitTops {
            rules["tk1." + name] = drawn { _ in
                manager.drawBackground(forGlyphRange: glyphs, at: CGPoint(x: 0, y: top))
                manager.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: 0, y: top))
            }
            rules["tk2." + name] = drawn { context in
                for fragment in fragments {
                    let origin = fragment.layoutFragmentFrame.origin
                    fragment.draw(at: CGPoint(x: origin.x, y: origin.y + top), in: context)
                }
            }
        }
        // The rule the pictures are drawn by (`ChatRowText.labelTop`).
        if let got = ChatRowText.draw(text, size: size, labelHeight: size.height, scale: scale, traits: traits),
           let gotData = got.contents.dataProvider?.data {
            rules["anchored"] = differingRows(wantData, gotData, bytesPerRow: want.bytesPerRow, otherBytesPerRow: got.contents.bytesPerRow,
                                              rows: min(want.height, got.height))
        }
        line["rules"] = rules
        // Each line of text's first pixel row, in the label's drawing and in the centered one: which lines sit apart, and by how much.
        if want.height >= 100 || exact.isEmpty, let mine = differ(center).image {
            line["bands"] = ["label": bands(want), "own": bands(mine)]
        }
        line["snug"] = Double(snug)
        line["scale"] = Double(scale)
        lines.append(line)
    }

    /// The first pixel row of each run of rows with ink in them (a line of text, most often), and the row after the run's last.
    private static func bands(_ image: CGImage) -> [[Int]] {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return [] }
        let perRow = image.bytesPerRow
        guard CFDataGetLength(data) >= perRow * image.height else { return [] }
        var out: [[Int]] = []
        var start = -1
        for row in 0..<image.height {
            var ink = false
            let base = bytes + row * perRow
            var index = 0
            while index < perRow {
                if base[index] != 0 { ink = true; break }
                index += 1
            }
            if ink, start < 0 { start = row }
            if !ink, start >= 0 {
                out.append([start, row])
                start = -1
            }
        }
        if start >= 0 { out.append([start, image.height]) }
        return Array(out.prefix(16))
    }

    private static func differingRows(_ a: CFData, _ b: CFData, bytesPerRow: Int, otherBytesPerRow: Int, rows: Int) -> Int {
        guard bytesPerRow == otherBytesPerRow, let first = CFDataGetBytePtr(a), let second = CFDataGetBytePtr(b),
              CFDataGetLength(a) >= bytesPerRow * rows, CFDataGetLength(b) >= bytesPerRow * rows else { return -1 }
        var count = 0
        for row in 0..<rows where memcmp(first + row * bytesPerRow, second + row * bytesPerRow, bytesPerRow) != 0 { count += 1 }
        return count
    }
}
#endif

/// Pictures of native rows' text, drawn off the main thread for the rows a reader is about to
/// reach (`ChatTranscriptList.picturesAhead`) and kept while they are near: by row, revision,
/// state and look, one picture per text run in `ChatNativeLayout.pictureTexts`' order.
@MainActor
final class ChatRowPictures {
    #if DEBUG
    private let liveToken = LiveCount.Token("ChatRowPictures")
    #endif
    struct Key: Hashable, Sendable {
        var id: String
        var revision: Int
        var expanded: Bool
        /// The layout's environment and the colors' look (`ChatRowLookup.pictureLook`).
        var look: Int
    }

    /// A row's pictures, for the labels that show them.
    struct Ref {
        var pictures: ChatRowPictures
        var key: Key
    }

    /// What one row's pictures are drawn from, handed to a background task.
    struct Job: @unchecked Sendable {
        var key: Key
        var texts: [ChatNativeLayout.Text]
        var scale: CGFloat
        var traits: UITraitCollection
    }

    private struct Made: Sendable {
        var key: Key
        var pictures: [ChatTextPicture?]
        var bytes: Int
        /// What drawing them took, off the main thread.
        var seconds: Double
    }

    private struct Entry {
        var pictures: [ChatTextPicture?]
        var bytes: Int
        var used: Int
    }

    /// The most the pictures kept may take (their pixels' bytes), by the phone's memory: 1/128 of
    /// it, from 32 MB (a 4 GB phone: about three screens of text at 3x) to 96 MB (12 GB: eight).
    /// `CMUX_MOBILE_CHAT_PICTURE_MB` sets it for one launch of a developer build.
    static let fullBudget: Int = {
        #if DEBUG
        if let megabytes = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_PICTURE_MB"].flatMap(Int.init), megabytes > 0 {
            return megabytes << 20
        }
        #endif
        return Int(min(max(ProcessInfo.processInfo.physicalMemory / 128, 32 << 20), 96 << 20))
    }()

    /// At most `pressedBudget` for a minute after a memory warning (`relieve`).
    var budget: Int { CACurrentMediaTime() < pressedUntil ? min(Self.fullBudget, Self.pressedBudget) : Self.fullBudget }
    /// What the pictures keep for a minute after a memory warning: the smallest budget any device gets.
    static let pressedBudget = 32 << 20
    private var pressedUntil: CFTimeInterval = 0
    /// Counts each `relieve` and `reset`: pictures drawn for what was let go are not kept when they land.
    private var generation = 0

    /// A memory warning: every picture kept goes (a label on screen keeps the one it shows; nothing
    /// else holds one), what is on its way is not kept, and for a minute no more than `pressedBudget` is.
    func relieve() {
        ChatPerfSignal.count("chat.textPicturesPurgedMB", Double(bytes) / Double(1 << 20))
        pressedUntil = CACurrentMediaTime() + 60
        forget()
    }

    /// The look, the text size, the width or the wrap setting changed: no picture kept can be shown again.
    func reset() {
        guard !entries.isEmpty || !queue.isEmpty || !drawing.isEmpty else { return }
        forget()
    }

    private func forget() {
        entries = [:]
        queue = []
        queued = []
        drawing = [:]
        rank = [:]
        bytes = 0
        generation &+= 1
        ChatPerfSignal.gauge("chat.textPictureMB", 0)
    }

    /// What the picture of a text run of `size` takes (0: over the limit, drawn on the spot).
    nonisolated static func bytes(_ size: CGSize, scale: CGFloat) -> Int {
        let pixels = Int(size.width * scale) * Int(size.height * scale)
        return pixels > 0 && pixels <= ChatRowText.pictureLimit ? pixels * 4 : 0
    }

    private var entries: [Key: Entry] = [:]
    /// Rows wanted and not drawn yet, nearest the reader first, and the ones being drawn now.
    private var queue: [Job] = []
    private var queued: Set<Key> = []
    private var drawing: [Key: Int] = [:]
    private var working = false
    /// The rows around the reader and how near each is (0: nearest), as last asked (`want`).
    private var rank: [Key: Int] = [:]
    private var bytes = 0
    private var clock = 0

    /// Text run `index` of row `key`, if drawn.
    func picture(_ key: Key, _ index: Int) -> ChatTextPicture? {
        guard let entry = entries[key], index < entry.pictures.count else { return nil }
        if entry.used != clock {
            clock += 1
            entries[key]?.used = clock
        }
        return entry.pictures[index]
    }

    func has(_ key: Key) -> Bool { entries[key] != nil || drawing[key] != nil }

    /// What row `key`'s pictures take, when they are drawn or being drawn (nil: neither).
    func bytes(_ key: Key) -> Int? { entries[key]?.bytes ?? drawing[key] }

    /// Why text run `index` of row `key` has no picture to show (the bench's `textSpot…` counts).
    func missing(_ key: Key, _ index: Int) -> String {
        if let entry = entries[key] { return index < entry.pictures.count && entry.pictures[index] == nil ? "Big" : "Misfit" }
        if drawing[key] != nil { return "Drawing" }
        return queued.contains(key) ? "Queued" : "Unasked"
    }

    /// `jobs` are the rows wanted now, nearest the reader first: those not drawn yet are drawn off
    /// the main thread in that order, a few at a time, and rows asked for before and no longer
    /// wanted are let go. `window`: every row around the reader, nearest first (drawn or not): what
    /// is kept when the pictures are over their budget.
    func want(_ jobs: [Job], window: [Key]) {
        rank = [:]
        for (index, key) in window.enumerated() where rank[key] == nil { rank[key] = index }
        queue = jobs.filter { !has($0.key) }
        queued = Set(queue.map(\.key))
        guard !working, !queue.isEmpty else { return }
        working = true
        Task { [weak self] in
            while let self, let batch = self.next() {
                let generation = self.generation
                let made = await Task.detached(priority: .userInitiated) { batch.map { ChatRowPictures.make($0) } }.value
                // Let go while they were drawn (a memory warning, another look): not kept.
                if generation == self.generation { self.land(made) }
            }
            self?.working = false
        }
    }

    /// Whether row `key` is on its way or drawn.
    func wants(_ key: Key) -> Bool { has(key) || queued.contains(key) }

    /// The next rows to draw: about a screen's worth of text.
    private func next() -> [Job]? {
        var batch: [Job] = []
        var pixels = 0.0
        while let job = queue.first, batch.isEmpty || pixels < 3_000_000 {
            queue.removeFirst()
            queued.remove(job.key)
            guard !has(job.key) else { continue }
            let bytes = job.texts.reduce(0) { $0 + Self.bytes($1.frame.size, scale: job.scale) }
            drawing[job.key] = bytes
            batch.append(job)
            pixels += Double(bytes / 4)
        }
        return batch.isEmpty ? nil : batch
    }

    nonisolated private static func make(_ job: Job) -> Made {
        var total = 0
        let began = CACurrentMediaTime()
        let pictures = job.texts.map { text -> ChatTextPicture? in
            guard ChatRowPictures.bytes(text.frame.size, scale: job.scale) > 0 else { return nil }
            let picture = ChatRowText.draw(text.text, size: text.frame.size, labelHeight: text.frame.height, scale: job.scale, traits: job.traits)
            total += picture?.bytes ?? 0
            return picture
        }
        return Made(key: job.key, pictures: pictures, bytes: total, seconds: CACurrentMediaTime() - began)
    }

    /// What a row's text is drawn for, handed to the task that lays the streaming answer's last
    /// block out (`ChatNativeLayouts.makeAside`): the pictures' look, as `key` had it when asked.
    struct Look: @unchecked Sendable {
        var look: Int
        var scale: CGFloat
        var traits: UITraitCollection
    }

    /// `devswitch.chat.tailPicture` at `ahead`: the running answer's last block, laid out off the
    /// main thread (`chat.streamTail`), has its text drawn there too, so a reveal hands a picture
    /// over where today (`spot`) the label draws the whole block on the main thread at each
    /// reveal. Only where labels show pictures (`chat.rowText` at `picture`). Developer builds
    /// only, read once a launch; `CMUX_MOBILE_CHAT_TAIL_PICTURE` says it for one launch.
    static let drawsTailAhead: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_TAIL_PICTURE"] { return asked == "ahead" }
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.tailPicture")) == "ahead"
        #else
        return false
        #endif
    }()

    /// `texts` drawn as `want`'s jobs draw them. Any thread.
    nonisolated static func draw(_ texts: [ChatNativeLayout.Text], for look: Look) -> [ChatTextPicture?] {
        texts.map { text in
            bytes(text.frame.size, scale: look.scale) > 0
                ? ChatRowText.draw(text.text, size: text.frame.size, labelHeight: text.frame.height, scale: look.scale, traits: look.traits) : nil
        }
    }

    /// Pictures drawn with a row's layout (`draw`) become the row's at `key`; those of the text it
    /// showed before (`old`) go, so a streaming block keeps one set.
    func keep(_ pictures: [ChatTextPicture?], at key: Key, dropping old: Key?) {
        if let old, old != key, let entry = entries[old] {
            bytes -= entry.bytes
            entries[old] = nil
        }
        land([Made(key: key, pictures: pictures, bytes: pictures.reduce(0) { $0 + ($1?.bytes ?? 0) }, seconds: 0)])
        ChatPerfSignal.count("chat.tailPicture")
    }

    private func land(_ made: [Made]) {
        let landBegan = ChatTextCounts.cpuMs()
        defer { ChatTextCounts.add("chat.textLandMs", ChatTextCounts.cpuMs() - landBegan) }
        for item in made {
            drawing[item.key] = nil
            clock += 1
            bytes += item.bytes - (entries[item.key]?.bytes ?? 0)
            entries[item.key] = Entry(pictures: item.pictures, bytes: item.bytes, used: clock)
        }
        ChatPerfSignal.count("chat.textPicturesMade", Double(made.count))
        ChatPerfSignal.count("chat.textPicturesOffMainMs", made.reduce(0) { $0 + $1.seconds } * 1000)
        // Over the budget: rows no longer around the reader go first (the ones used longest ago
        // before the rest), then the farthest of those around it, and those only down to the budget.
        let budget = budget
        if bytes > budget {
            let far = entries.filter { rank[$0.key] == nil }.sorted { $0.value.used < $1.value.used }
            for (key, entry) in far {
                guard bytes > budget * 3 / 4 else { break }
                bytes -= entry.bytes
                entries[key] = nil
            }
            if bytes > budget {
                for (key, entry) in entries.sorted(by: { (rank[$0.key] ?? 0) > (rank[$1.key] ?? 0) }) {
                    guard bytes > budget else { break }
                    bytes -= entry.bytes
                    entries[key] = nil
                    ChatPerfSignal.count("chat.textPicturesDroppedNear")
                }
            }
        }
        ChatPerfSignal.gauge("chat.textPictureMB", Double(bytes) / Double(1 << 20))
    }
}

extension ChatNativeLayout {
    /// The row's text runs in the order its cell gives them labels: what `ChatRowPictures` draws.
    var pictureTexts: [Text] {
        switch content {
        case .drawn(let drawn): drawn.texts + drawn.scrollers.map(\.text)
        case .code(let code): [Text(text: code.body, frame: CGRect(origin: .zero, size: code.bodySize), isHeader: false)]
        case .table(let table): table.cells
        }
    }
}
#endif
