import AppKit
import CmuxNextDesign

/// One block of a README: a heading, a paragraph or list item, or a code block, with its inline runs.
nonisolated struct AppStoreMarkdownBlock: Sendable, Hashable {
    enum Kind: Sendable, Hashable {
        case heading(Int)
        case paragraph
        case bullet
        case code
    }

    var kind: Kind
    /// The inline runs (bold, italic, code, links) as Foundation's Markdown parser reads them.
    var text: AttributedString

    /// Splits `markdown` into blocks (headings, paragraphs, list items, fenced code). Plain Swift, no
    /// AppKit: the store parses off the main actor and only draws on it. HTML and images stay as text.
    static func parse(_ markdown: String) -> [AppStoreMarkdownBlock] {
        var blocks: [AppStoreMarkdownBlock] = []
        var paragraph: [String] = []
        var code: [String]?
        func inline(_ text: String) -> AttributedString {
            (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        }
        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(AppStoreMarkdownBlock(kind: .paragraph, text: inline(paragraph.joined(separator: " "))))
            paragraph = []
        }
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false).prefix(2000) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if let lines = code {
                    blocks.append(AppStoreMarkdownBlock(kind: .code, text: AttributedString(lines.joined(separator: "\n"))))
                    code = nil
                } else {
                    flush()
                    code = []
                }
                continue
            }
            if code != nil {
                code?.append(line)
                continue
            }
            if trimmed.isEmpty {
                flush()
            } else if let level = Self.headingLevel(trimmed) {
                flush()
                let title = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                blocks.append(AppStoreMarkdownBlock(kind: .heading(level), text: inline(title)))
            } else if let item = Self.listItem(trimmed) {
                flush()
                blocks.append(AppStoreMarkdownBlock(kind: .bullet, text: inline(item)))
            } else {
                paragraph.append(trimmed)
            }
        }
        if let lines = code { blocks.append(AppStoreMarkdownBlock(kind: .code, text: AttributedString(lines.joined(separator: "\n")))) }
        flush()
        return blocks
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }

    private static func listItem(_ line: String) -> String? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) { return String(line.dropFirst(2)) }
        let digits = line.prefix(while: \.isNumber)
        if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") { return String(line.dropFirst(digits.count + 2)) }
        return nil
    }
}

/// A README drawn natively: the type scale's fonts and the theme's inks, selectable, links opening in
/// cmux's browser. Read-only; it sizes to its text at the width it is given.
final class AppStoreMarkdownView: NSTextView, NSTextViewDelegate {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor, appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct RenderKey: Equatable {
        let primary: ColorKey
        let secondary: ColorKey
        let focusRing: ColorKey
        let selection: ColorKey
        let heading: CGFloat
        let title: CGFloat
        let body: CGFloat
        let detail: CGFloat
        let userScale: CGFloat
        let space1: CGFloat
        let space2: CGFloat
        let space3: CGFloat
        let space4: CGFloat
    }

    private let openLink: @MainActor (URL) -> Void
    private let fixedWidth: CGFloat
    private let blocks: [AppStoreMarkdownBlock]
    private var renderedKey: RenderKey?
    private var cachedHeight: CGFloat?
    var renderBlocks: @MainActor ([AppStoreMarkdownBlock]) -> NSAttributedString = { AppStoreMarkdownView.render($0) }

    init(blocks: [AppStoreMarkdownBlock], width: CGFloat, openLink: @escaping @MainActor (URL) -> Void) {
        self.openLink = openLink
        self.blocks = blocks
        fixedWidth = width
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10), textContainer: container)
        isEditable = false
        isSelectable = true
        drawsBackground = false
        isRichText = true
        textContainerInset = .zero
        translatesAutoresizingMaskIntoConstraints = false
        delegate = self
        applyText()
        widthAnchor.constraint(equalToConstant: width).isActive = true
        setAccessibilityIdentifier("cmux.appStore.listing.readme")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        openLink = { _ in }
        blocks = []
        fixedWidth = frameRect.width
        super.init(frame: frameRect, textContainer: container)
    }

    override var intrinsicContentSize: NSSize {
        if let cachedHeight { return NSSize(width: fixedWidth, height: cachedHeight) }
        guard let layoutManager, let textContainer else { return NSSize(width: fixedWidth, height: 0) }
        layoutManager.ensureLayout(for: textContainer)
        let height = ceil(layoutManager.usedRect(for: textContainer).height)
        cachedHeight = height
        return NSSize(width: fixedWidth, height: height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyText()
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, url.scheme == "https" || url.scheme == "http" else { return true }
        openLink(url)
        return true
    }

    func applyText() {
        let appearance = effectiveAppearance
        var rendered: NSAttributedString?
        var nextKey: RenderKey?
        var shouldUpdate = false
        performWithTheme {
            if let primary = ColorKey(Palette.textPrimary, appearance: appearance),
               let secondary = ColorKey(Palette.textSecondary, appearance: appearance),
               let focusRing = ColorKey(Palette.focusRing, appearance: appearance),
               let selection = ColorKey(Palette.textSelection, appearance: appearance) {
                nextKey = RenderKey(
                    primary: primary, secondary: secondary, focusRing: focusRing, selection: selection,
                    heading: TypeScale.heading, title: TypeScale.title, body: TypeScale.body, detail: TypeScale.detail,
                    userScale: Typography.userScale,
                    space1: Metrics.space1, space2: Metrics.space2, space3: Metrics.space3, space4: Metrics.space4
                )
            }
            if nextKey == nil || renderedKey != nextKey {
                rendered = renderBlocks(blocks)
                linkTextAttributes = [.foregroundColor: Palette.focusRing, .underlineStyle: NSUnderlineStyle.single.rawValue]
                selectedTextAttributes = [.backgroundColor: Palette.textSelection]
                shouldUpdate = true
            }
        }
        guard shouldUpdate, let rendered else { return }
        renderedKey = nextKey
        cachedHeight = nil
        textStorage?.setAttributedString(rendered)
        invalidateIntrinsicContentSize()
    }

    private static func immutableStyle(_ configure: (NSMutableParagraphStyle) -> Void) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        configure(style)
        return (style.copy() as? NSParagraphStyle) ?? style
    }

    /// The blocks as one attributed string, in the current theme scope.
    static func render(_ blocks: [AppStoreMarkdownBlock]) -> NSAttributedString {
        let h1Font = Typography.system(size: TypeScale.heading, weight: TypeScale.emphasis)
        let h2Font = Typography.system(size: TypeScale.title, weight: TypeScale.emphasis)
        let h3Font = Typography.system(size: TypeScale.body, weight: TypeScale.emphasis)
        let bodyFont = Typography.system(size: TypeScale.body)
        let monoFont = Typography.system(.monospaced, size: TypeScale.detail)
        let primaryInk = Palette.textPrimary
        let secondaryInk = Palette.textSecondary
        let paragraphStyle = immutableStyle { $0.paragraphSpacing = Metrics.space2 }
        let headingStyle = immutableStyle {
            $0.paragraphSpacing = Metrics.space2
            $0.paragraphSpacingBefore = Metrics.space3
        }
        let bulletStyle = immutableStyle {
            $0.headIndent = Metrics.space4
            $0.firstLineHeadIndent = 0
            $0.paragraphSpacing = Metrics.space1
        }
        let codeStyle = immutableStyle {
            $0.headIndent = Metrics.space3
            $0.firstLineHeadIndent = Metrics.space3
            $0.paragraphSpacing = Metrics.space2
        }
        var italicFonts: [NSFont: NSFont] = [:]
        let bulletPrefix = NSAttributedString(string: "•\t", attributes: [.font: bodyFont])
        let out = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            let base: NSFont
            let ink: NSColor
            let style: NSParagraphStyle
            switch block.kind {
            case .heading(let level):
                base = level <= 1 ? h1Font : level == 2 ? h2Font : h3Font
                ink = primaryInk
                style = index == 0 ? paragraphStyle : headingStyle
            case .paragraph:
                base = bodyFont
                ink = primaryInk
                style = paragraphStyle
            case .bullet:
                base = bodyFont
                ink = primaryInk
                style = bulletStyle
            case .code:
                base = monoFont
                ink = secondaryInk
                style = codeStyle
            }
            let blockStart = out.length
            if block.kind == .bullet { out.append(bulletPrefix) }
            for run in block.text.runs {
                let piece = String(block.text[run.range].characters)
                var font = base
                if let intent = run.inlinePresentationIntent {
                    if intent.contains(.code) { font = monoFont }
                    else if intent.contains(.stronglyEmphasized) {
                        font = base.pointSize == bodyFont.pointSize ? h3Font : Typography.system(size: base.pointSize, weight: TypeScale.emphasis)
                    } else if intent.contains(.emphasized) {
                        if let cached = italicFonts[base] {
                            font = cached
                        } else {
                            let converted = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
                            italicFonts[base] = converted
                            font = converted
                        }
                    }
                }
                var attributes: [NSAttributedString.Key: Any] = [.font: font]
                if let link = run.link { attributes[.link] = link }
                out.append(NSAttributedString(string: piece, attributes: attributes))
            }
            let blockLength = out.length - blockStart
            if blockLength > 0 {
                out.addAttributes([.paragraphStyle: style, .foregroundColor: ink], range: NSRange(location: blockStart, length: blockLength))
            }
            if index < blocks.count - 1 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: base, .paragraphStyle: style]))
            }
        }
        return out
    }
}
