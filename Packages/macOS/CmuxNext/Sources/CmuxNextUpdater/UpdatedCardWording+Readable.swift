import Foundation

nonisolated extension UpdatedCardWording {
    // MARK: Readable changes (readableChange.ts)

    enum ChangeGroup: String, Sendable { case new, fixed, changed }

    struct Readable: Equatable, Sendable {
        var title: String
        var isInternal: Bool
        var group: ChangeGroup
    }

    static let internalTypes: Set<String> = [
        "ci", "test", "tests", "refactor", "docs", "doc", "chore", "style", "build", "lint", "release-note", "release-notes",
        "revert", "merge", "bench", "gallery",
    ]
    static let internalScopes: Set<String> = [
        "ci", "nightly", "fleet", "release", "build", "tests", "test", "gallery", "crash", "lint", "docs", "feat-cmux-next",
        "browser-parity", "first-party-apps", "browser-automation", "automation", "daemon", "protocol", "sdk", "cmux-tui",
        "app-ffi", "backend", "nightly-next", "e2e", "harness", "deps", "cmux-git", "cmux-tui-core", "release-notes", "appcast",
    ]
    static let productWords: Set<String> = ["cmux", "next", "cmux-next", "cmuxnext"]

    static func withoutWorkCodes(_ text: String) -> String {
        WordingFastPath.withoutWorkCodes(text)
    }

    static func plainLine(_ text: String) -> String {
        let out = WordingFastPath.stripEdgePunct(WordingFastPath.stripCmuxArea(withoutWorkCodes(text)))
        return out.isEmpty ? "" : capitalized(out)
    }

    /// readableChange.ts `capitalized`: a leading brand ("macOS") keeps its casing.
    static func capitalized(_ text: String) -> String {
        WordingFastPath.hasLeadingBrand(text) ? text : upperFirst(text)
    }

    static func strip(_ text: String) -> String {
        WordingFastPath.stripEdgeDots(trim(WordingFastPath.stripRefs(withoutWorkCodes(text))))
    }

    /// A machine-made line (a commit subject, or a summary line made from one) as summary_entry reads it.
    static func readableChange(_ subject: String) -> Readable {
        var text = withoutWorkCodes(subject)
        func internalChange(_ title: String) -> Readable { Readable(title: capitalized(strip(title)), isInternal: true, group: .changed) }
        if text.isEmpty || WordingFastPath.isMergeRevertBead(text) { return internalChange(text) }
        var group = ChangeGroup.changed
        while let match = WordingFastPath.matchConventional(text) {
            let kind = match.type.lowercased()
            let rest = match.rest
            let scopes = match.scope.lowercased().split(separator: ",", omittingEmptySubsequences: false)
            if internalTypes.contains(kind) || scopes.contains(where: { internalScopes.contains(trim(String($0))) }) {
                return internalChange(rest)
            }
            if kind != "feat" && kind != "fix" && kind != "perf" {
                if kind != "cmux-next" && kind != "cmuxnext" { return internalChange(rest) }
                text = rest
                continue
            }
            group = kind == "feat" ? .new : kind == "fix" ? .fixed : .changed
            text = rest
            break
        }
        while let label = WordingFastPath.matchLabel(text) {
            let rest = label.rest
            let words = label.area.lowercased()
                .split(separator: " ", omittingEmptySubsequences: false).map(String.init).filter { !productWords.contains($0) }
            let scopes = label.scope.lowercased()
                .split(separator: ",", omittingEmptySubsequences: false).map { trim(String($0)) }.filter { !$0.isEmpty }
            if (words + scopes).contains(where: { P.internalAreaShape.test($0) || internalTypes.contains($0) }) {
                return internalChange(rest)
            }
            text = rest
        }
        text = strip(WordingFastPath.stripCmuxArea(WordingFastPath.stripAreaPrefix(text)))
        if text.isEmpty || WordingWordScanners.matchesInternalWordsOrBackend(text)
            || WordingWordScanners.matchesCodeLikeAfterBrands(text)
            || WordingWordScanners.matchesToolName(text)
            || WordingWordScanners.matchesPrNumber(text)
            || WordingWordScanners.matchesSquashRepair(text) {
            return internalChange(text)
        }
        if group == .changed {
            group = WordingFastPath.leadingVerbGroup(text)
        }
        return Readable(title: capitalized(text), isInternal: false, group: group)
    }

    /// A human-written title: only bead ids and the product's own label come off.
    static func tidyTitle(_ title: String) -> String {
        capitalized(plainLine(strip(WordingFastPath.stripProductLabel(title))))
    }

    /// The subject a `Revert "…"` commit undoes, else nil.
    static func revertedSubject(_ subject: String) -> String? {
        WordingFastPath.revertedSubject(subject)
    }

    /// A title of at most `limit` UTF-16 units: the text when it fits, else its first clause when that
    /// fits, has three words and does not end on a joining word, else nil.
    static func shortTitle(_ text: String, limit: Int = 60) -> String? {
        let clean = WordingFastPath.stripTrailingDots(trim(text))
        if length(clean) <= limit { return clean }
        let ns = clean as NSString
        for match in P.clause.matches(clean) {
            let before = ns.substring(to: match.range.location)
            if openParens(before) > 0 { continue }
            let head = P.trailingJoinPunct.replacingAll(in: before)
            if length(head) > limit { return nil }
            if head.components(separatedBy: " ").count >= 3 && !P.dangling.test(head) { return head }
        }
        return nil
    }

    static func openParens(_ text: String) -> Int {
        var depth = 0
        for char in text {
            if char == "(" { depth += 1 } else if char == ")" && depth > 0 { depth -= 1 }
        }
        return depth
    }

    /// What follows `title` in `full`, as a summary.
    static func titleTail(_ full: String, _ title: String) -> String {
        let ns = full as NSString
        let after = length(title) <= ns.length ? ns.substring(from: length(title)) : ""
        return trim(P.wholeParen.replacingAll(in: P.leadingJoinPunct.replacingAll(in: after), with: "$1"))
    }

    /// The area a commit subject names, lowercased ("sidebar" from "cmux-next sidebar: …"), else nil.
    static func changeArea(_ subject: String) -> String? {
        guard subject.utf8.contains(0x3A) else { return nil }
        var text = subject.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var area: String?
        while let match = WordingFastPath.matchConventional(text) {
            let kind = match.type.lowercased()
            let rest = match.rest
            if kind != "cmux-next" && kind != "cmuxnext" {
                let scope = trim(match.scope.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? "").lowercased()
                area = !scope.isEmpty && !productWords.contains(scope) ? scope : nil
                text = rest
                break
            }
            text = rest
        }
        while let label = WordingFastPath.matchLabel(text) {
            let words = label.area.lowercased()
                .split(separator: " ", omittingEmptySubsequences: false).map(String.init).filter { !productWords.contains($0) }
            if !words.isEmpty { area = words.joined(separator: " ") }
            text = label.rest
        }
        return area
    }

    struct PlainChange: Equatable, Sendable {
        var title: String
        var detail: String?
    }

    static func judged(_ text: String) -> Readable {
        let (replaced, _) = WordingFastPath.replaceUINames(text)
        return readableChange(replaced)
    }

    /// Whether `text` says how the app is built rather than what a person sees.
    static func isJargon(_ text: String) -> Bool {
        isJargon(text, knownNotInternal: nil)
    }

    private static func isJargon(_ text: String, knownNotInternal: String?) -> Bool {
        let unquoted = WordingFastPath.stripQuoted(text)
        if WordingWordScanners.matchesJargonSignals(unquoted: unquoted, original: text) {
            return true
        }
        if let known = knownNotInternal, unquoted == known {
            return false
        }
        return judged(unquoted).isInternal
    }

    static func pluralNoun(_ noun: String) -> String {
        let word = trim(noun)
        let plural = P.endsInS.test(word) ? word : P.consonantY.test(word) ? "\(word.dropLast())ies" : "\(word)s"
        return capitalized(plural)
    }

    /// A known shape of builder's line said the way a person notices it, else nil.
    static func rewritten(_ text: String) -> String? {
        guard WordingWordScanners.mayRewrite(text) else { return nil }
        if P.connection.test(text) && P.clearer.test(text) {
            let thing = P.connectedThing.first(text).flatMap { P.connectedThing.group($0, 1, in: text) }
            let name = thing.map { capitalized($0.lowercased() == "ios" ? "iOS" : $0) } ?? "cmux"
            return "\(name) connects with clearer status"
        }
        if P.loadingWord.test(text) && (P.timing.test(text) || P.waitsOrFlash.test(text)) {
            let noun = P.possessiveLoading.first(text).flatMap { P.possessiveLoading.group($0, 1, in: text) }
            return "\(noun.map(pluralNoun) ?? "Pages") no longer flash a loading state"
        }
        if let redesigned = P.redesign.first(text).flatMap({ P.redesign.group($0, 1, in: text) }), !isJargon(redesigned) {
            return "\(capitalized(redesigned)) has a new design"
        }
        return nil
    }

    /// A change's title and detail as the popover says them, or nil when nothing a person sees changed.
    static func plainChange(_ title: String, detail: String?, language: String, past: Bool = true) -> PlainChange? {
        if !WordingFastPath.isEnglishCode(language) { return PlainChange(title: title, detail: detail?.isEmpty == false ? detail : nil) }
        let raw = strip(plainLine(WordingFastPath.stripPrParen(title)))
        if raw.isEmpty { return nil }
        if let plain = rewritten(raw) { return PlainChange(title: plain) }
        let readableResult = readableChange(raw)
        let text = readableResult.title.isEmpty ? raw : readableResult.title
        let (rawNoUI, uiChanged) = WordingFastPath.replaceUINames(raw)
        let rawIsInternal = uiChanged ? readableChange(rawNoUI).isInternal : readableResult.isInternal
        if rawIsInternal { return nil }
        if isJargon(text, knownNotInternal: uiChanged ? nil : raw) { return nil }
        let line = detail.map { trim(plainLine(WordingFastPath.stripRefs(WordingFastPath.stripPrParen($0)))) } ?? ""
        return PlainChange(title: past ? pastTense(capitalized(text)) : capitalized(text),
                           detail: !line.isEmpty && !isJargon(line) ? capitalized(line) : nil)
    }

    static let pastForms: [String: String] = [
        "add": "Added", "fix": "Fixed", "keep": "Kept", "stop": "Stopped", "remove": "Removed", "restore": "Restored",
        "improve": "Improved", "change": "Changed", "rename": "Renamed", "reduce": "Reduced", "update": "Updated", "hide": "Hid",
        "move": "Moved", "allow": "Allowed", "enable": "Enabled", "support": "Added support for", "speed": "Sped",
    ]

    static func pastTense(_ text: String) -> String {
        WordingFastPath.pastTense(text)
    }

    // MARK: Text helpers

    static func trim(_ text: String) -> String { WordingFastPath.trimFast(text) }
    static func length(_ text: String) -> Int { (text as NSString).length }
    static func lowerFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return String(first).lowercased() + text.dropFirst()
    }
}
