#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// SPEC 4.6 code card: `codeBg`, radius 20, 40 pt header with language and
/// copy, mono body in a horizontal scroll view, capped height with a fade and
/// "Show all N lines".
public struct CodeCard: View {
    let language: String?
    let code: String
    var title: String?
    var maxHeight: CGFloat
    /// Lines shown once opened (0: capped). A long output opens `revealLines` at a time: a 70 KB tool
    /// output laid out whole stalled the tap that opened it.
    @State private var shownLines = 0
    @State private var copied = false
    @State private var copiedReset: Task<Void, Never>?
    @ScaledMetric(relativeTo: .footnote) private var codeSize: CGFloat = 13
    /// Settings → Terminal → Wrap code and diff lines.
    @AppStorage(CmuxMobilePreferences.Key.wrapCode) private var wrapCode = CmuxMobilePreferences.defaultWrapCode

    public init(language: String?, code: String, title: String? = nil, maxHeight: CGFloat = 480) {
        self.language = language
        self.code = code
        self.title = title
        self.maxHeight = maxHeight
    }

    private var lineCount: Int { code.reduce(1) { $1 == "\n" ? $0 + 1 : $0 } }
    private var lineHeight: CGFloat { codeSize * 1.46 }
    private var isCapped: Bool { shownLines == 0 && CGFloat(lineCount) * lineHeight + 20 > maxHeight }
    /// Lines opened with each Show more.
    static let revealLines = 400

    /// The code the card lays out: capped, only the lines its cap shows (a 70 KB output was highlighted and
    /// laid out whole under a 248 pt window); opened, the lines opened so far.
    private var visibleCode: String {
        if isCapped { return Self.prefix(code, lines: Int(maxHeight / max(lineHeight, 1)) + 4) }
        if shownLines > 0, shownLines < lineCount { return Self.prefix(code, lines: shownLines) }
        return code
    }

    /// The first `lines` lines of `text`.
    static func prefix(_ text: String, lines: Int) -> String {
        var count = 0
        var index = text.utf8.startIndex
        while index != text.utf8.endIndex {
            if text.utf8[index] == 0x0A {
                count += 1
                if count == lines { return String(text[..<index]) }
            }
            index = text.utf8.index(after: index)
        }
        return text
    }

    private func reveal() {
        let next = shownLines == 0 ? Self.revealLines : shownLines + Self.revealLines
        withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { shownLines = next >= lineCount ? Int.max : next }
    }

    private var moreLabel: String {
        let left = lineCount - shownLines
        let step = Self.revealLines
        if shownLines == 0 {
            return lineCount <= step
                ? String(localized: "mobile.markdown.showAllLines", defaultValue: "Show all \(lineCount) lines", bundle: .module)
                : String(localized: "mobile.markdown.showSomeOf", defaultValue: "Show \(step) of \(lineCount.formatted()) lines", bundle: .module)
        }
        return left <= step
            ? String(localized: "mobile.markdown.showLast", defaultValue: "Show the last \(left) lines", bundle: .module)
            : String(localized: "mobile.markdown.showMoreOf", defaultValue: "Show \(step) more of \(left.formatted()) lines", bundle: .module)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            HorizontalScroll(fillsWidth: wrapCode) {
                Text(CodeHighlightCache.shared.highlighted(visibleCode, language: language))
                    .font(.system(size: codeSize, design: .monospaced))
                    .lineSpacing(codeSize * 0.46)
                    // A hold selects the code; no transcript row has a long-press menu (Aziz, 2026-12-03).
                    .textSelection(.enabled)
                    .fixedSize(horizontal: !wrapCode, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                    // Wrapping: as wide as the card, so lines break instead of scrolling.
                    .scrollContentFrame(fills: wrapCode, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .trailingOverflowFade()
            .frame(maxHeight: isCapped ? maxHeight - 40 : nil, alignment: .top)
            .clipped()
            .overlay(alignment: .bottom) {
                if isCapped {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.cmuxMobileCodeBackground.opacity(0), .cmuxMobileCodeBackground], startPoint: .top, endPoint: .bottom)
                            .frame(height: 48)
                        Button(moreLabel) { reveal() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(Color.cmuxMobileCodeBackground)
                    }
                }
            }
            // Opened part way: the rest a tap at a time.
            if shownLines > 0, shownLines < lineCount {
                Button(moreLabel) { reveal() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
        }
        .background(Color.cmuxMobileCodeBackground, in: .rect(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: language == "diff" ? "plus.forwardslash.minus" : (isShell ? "terminal" : "chevron.left.forwardslash.chevron.right"))
                .font(.system(size: 13))
            Text(title ?? displayLanguage)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                copy()
            } label: {
                // 13 pt, the language glyph's size: at 15 it stood out of the header (Aziz, 2026-12-04:
                // "the copy button could benefit from being smaller"); the 44 pt target stays.
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 13))
                    .copyMorphTransition()
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
                    .padding(-6)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityLabel(copied ? Text(String(localized: "mobile.markdown.copied", defaultValue: "Copied", bundle: .module)) : Text(String(localized: "mobile.markdown.copyCode", defaultValue: "Copy code", bundle: .module)))
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 40)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.7), trigger: copied) { _, new in
            new && CmuxMobileTheme.standard.haptics.isEnabled
        }
    }

    private var isShell: Bool {
        ["bash", "sh", "shell", "zsh", "console"].contains(language?.lowercased() ?? "")
    }

    private var displayLanguage: String {
        guard let language, !language.isEmpty else { return "Code" }
        let names = ["swift": "Swift", "py": "Python", "python": "Python", "ts": "TypeScript", "typescript": "TypeScript",
                     "js": "JavaScript", "javascript": "JavaScript", "rs": "Rust", "rust": "Rust", "sh": "Bash", "bash": "Bash",
                     "zsh": "Zsh", "diff": "Diff", "json": "JSON", "yaml": "YAML", "toml": "TOML", "go": "Go", "tsx": "TSX", "md": "Markdown"]
        return names[language.lowercased()] ?? language.capitalized
    }

    private func copy() {
        UIPasteboard.general.string = code
        // The glyph morphs to a checkmark and back (a crossfade under Reduce Motion), as `CopyMorph`'s
        // does: VoiceOver hears "Copied", and a second copy restarts the hold instead of the first
        // one's reset cutting it short.
        withAnimation(.cmuxMobileSnap.crossfadeUnderReduceMotion) { copied = true }
        UIAccessibility.post(notification: .announcement, argument: String(localized: "mobile.markdown.copied", defaultValue: "Copied", bundle: .module))
        copiedReset?.cancel()
        copiedReset = Task {
            try? await Task.sleep(for: CopyMorph.hold)
            guard !Task.isCancelled else { return }
            withAnimation(.cmuxMobileSnap.crossfadeUnderReduceMotion) { copied = false }
        }
    }
}

/// Highlighted code by (language, text); the streaming tail misses, committed cards hit.
@MainActor
final class CodeHighlightCache {
    static let shared = CodeHighlightCache()
    private var cache: [String: AttributedString] = [:]
    private var order: [String] = []

    func highlighted(_ code: String, language: String?) -> AttributedString {
        let key = (language ?? "") + "\u{0}" + code
        if let hit = cache[key] { return hit }
        let value: AttributedString
        if language?.lowercased() == "diff" {
            value = Self.diff(code)
        } else {
            value = SyntaxHighlighter(language: language).highlight(code)
        }
        cache[key] = value
        order.append(key)
        if order.count > 200 { cache[order.removeFirst()] = nil }
        return value
    }

    /// ChatGPT-style diff card: text colors only (SPEC 6.8).
    static func diff(_ code: String) -> AttributedString {
        var output = AttributedString()
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            var piece = AttributedString(String(line) + (index < lines.count - 1 ? "\n" : ""))
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
                piece.foregroundColor = Color(uiColor: .tertiaryLabel)
            } else if line.hasPrefix("@@") {
                piece.foregroundColor = .cmuxMobileSyntaxFunction
            } else if line.hasPrefix("+") {
                piece.foregroundColor = .cmuxMobileDiffAddText
            } else if line.hasPrefix("-") {
                piece.foregroundColor = .cmuxMobileDiffDelText
            }
            output += piece
        }
        return output
    }
}
#endif
