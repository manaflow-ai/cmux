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
        let spaced = UpdatedCardWordingFastPath.collapseWhitespace(P.workCodes.replacingAll(in: text, with: " "))
        return trim(UpdatedCardWordingFastPath.stripSpaceBeforeStop(spaced))
    }

    static func plainLine(_ text: String) -> String {
        let out = UpdatedCardWordingFastPath.stripEdgePunct(P.cmuxArea.replacingFirst(in: withoutWorkCodes(text)))
        return out.isEmpty ? "" : capitalized(out)
    }

    /// readableChange.ts `capitalized`: a leading brand ("macOS") keeps its casing.
    static func capitalized(_ text: String) -> String {
        UpdatedCardWordingFastPath.isLeadingBrand(text) ? text : upperFirst(text)
    }

    static func strip(_ text: String) -> String {
        UpdatedCardWordingFastPath.stripEdgeDots(trim(P.refs.replacingAll(in: withoutWorkCodes(text))))
    }

    /// A machine-made line (a commit subject, or a summary line made from one) as summary_entry reads it.
    static func readableChange(_ subject: String) -> Readable {
        var text = withoutWorkCodes(subject)
        func internalChange(_ title: String) -> Readable { Readable(title: capitalized(strip(title)), isInternal: true, group: .changed) }
        if text.isEmpty || UpdatedCardWordingFastPath.isMergeRevertBead(text) { return internalChange(text) }
        var group = ChangeGroup.changed
        while let match = P.conventional.first(text) {
            let kind = (P.conventional.group(match, "type", in: text) ?? "").lowercased()
            let rest = P.conventional.group(match, "rest", in: text) ?? ""
            let scopes = (P.conventional.group(match, "scope", in: text) ?? "").lowercased()
                .split(separator: ",", omittingEmptySubsequences: false)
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
        while let label = P.label.first(text) {
            let rest = P.label.group(label, "rest", in: text) ?? ""
            let words = (P.label.group(label, "area", in: text) ?? "").lowercased()
                .split(separator: " ", omittingEmptySubsequences: false).map(String.init).filter { !productWords.contains($0) }
            let scopes = (P.label.group(label, "scope", in: text) ?? "").lowercased()
                .split(separator: ",", omittingEmptySubsequences: false).map { trim(String($0)) }.filter { !$0.isEmpty }
            if (words + scopes).contains(where: { P.internalAreaShape.test($0) || internalTypes.contains($0) }) {
                return internalChange(rest)
            }
            text = rest
        }
        text = strip(P.cmuxArea.replacingFirst(in: P.areaPrefix.replacingFirst(in: text)))
        if text.isEmpty || P.internalWords.test(text) || P.internalBackend.test(text)
            || P.codeLike.test(P.brands.replacingAll(in: text)) || P.toolName.test(text) || P.prNumber.test(text)
            || P.squashRepair.test(text) {
            return internalChange(text)
        }
        if group == .changed && P.newVerb.test(text) {
            group = .new
        } else if group == .changed && P.fixVerb.test(text) {
            group = .fixed
        }
        return Readable(title: capitalized(text), isInternal: false, group: group)
    }

    /// A human-written title: only bead ids and the product's own label come off.
    static func tidyTitle(_ title: String) -> String {
        capitalized(plainLine(strip(P.productLabel.replacingFirst(in: title))))
    }

    /// The subject a `Revert "…"` commit undoes, else nil.
    static func revertedSubject(_ subject: String) -> String? {
        UpdatedCardWordingFastPath.extractRevert(trim(subject))
    }

    /// A title of at most `limit` UTF-16 units: the text when it fits, else its first clause when that
    /// fits, has three words and does not end on a joining word, else nil.
    static func shortTitle(_ text: String, limit: Int = 60) -> String? {
        let clean = UpdatedCardWordingFastPath.stripTrailingDots(trim(text))
        if length(clean) <= limit { return clean }
        let utf16 = clean.utf16
        for match in P.clause.matches(clean) {
            let cutIdx = utf16.index(utf16.startIndex, offsetBy: match.range.location)
            let before = String(clean[..<cutIdx])
            if openParens(before) > 0 { continue }
            let head = UpdatedCardWordingFastPath.stripTrailingJoinPunct(before)
            if length(head) > limit { return nil }
            if UpdatedCardWordingFastPath.hasAtLeastThreeSpaceParts(head) && !P.dangling.test(head) { return head }
        }
        return nil
    }

    static func openParens(_ text: String) -> Int {
        UpdatedCardWordingFastPath.openParens(text)
    }

    /// What follows `title` in `full`, as a summary.
    static func titleTail(_ full: String, _ title: String) -> String {
        let titleLen = length(title)
        let utf16 = full.utf16
        let after = titleLen <= utf16.count ? String(full[utf16.index(utf16.startIndex, offsetBy: titleLen)...]) : ""
        return trim(UpdatedCardWordingFastPath.unwrapWholeParen(UpdatedCardWordingFastPath.stripLeadingJoinPunct(after)))
    }

    /// The area a commit subject names, lowercased ("sidebar" from "cmux-next sidebar: …"), else nil.
    static func changeArea(_ subject: String) -> String? {
        var text = subject.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var area: String?
        while let match = P.conventional.first(text) {
            let kind = (P.conventional.group(match, "type", in: text) ?? "").lowercased()
            let rest = P.conventional.group(match, "rest", in: text) ?? ""
            if kind != "cmux-next" && kind != "cmuxnext" {
                let scope = trim((P.conventional.group(match, "scope", in: text) ?? "")
                    .split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? "").lowercased()
                area = !scope.isEmpty && !productWords.contains(scope) ? scope : nil
                text = rest
                break
            }
            text = rest
        }
        while let label = P.label.first(text) {
            let words = (P.label.group(label, "area", in: text) ?? "").lowercased()
                .split(separator: " ", omittingEmptySubsequences: false).map(String.init).filter { !productWords.contains($0) }
            if !words.isEmpty { area = words.joined(separator: " ") }
            text = P.label.group(label, "rest", in: text) ?? ""
        }
        return area
    }

    struct PlainChange: Equatable, Sendable {
        var title: String
        var detail: String?
    }

    static func judged(_ text: String) -> Readable { readableChange(P.uiNames.replacingAll(in: text, with: "Apple")) }

    /// Whether `text` says how the app is built rather than what a person sees.
    static func isJargon(_ text: String) -> Bool {
        let unquoted = P.quoted.replacingAll(in: text)
        return P.jargon.test(unquoted) || P.jargonCased.test(unquoted) || P.builderVerb.test(unquoted) || P.timing.test(unquoted)
            || P.loadingLabel.test(text) || judged(unquoted).isInternal
    }

    static func pluralNoun(_ noun: String) -> String {
        let word = trim(noun)
        let utf8 = word.utf8
        let plural: String
        if let last = utf8.last, (last | 0x20) == 0x73 {
            plural = word
        } else if let last = utf8.last, (last | 0x20) == 0x79, utf8.count >= 2 {
            let prev = utf8[utf8.index(utf8.endIndex, offsetBy: -2)]
            if prev >= 0x80 {
                plural = P.consonantY.test(word) ? "\(word.dropLast())ies" : "\(word)s"
            } else {
                let p = prev | 0x20
                let isVowel = p == 0x61 || p == 0x65 || p == 0x69 || p == 0x6F || p == 0x75
                plural = isVowel ? "\(word)s" : "\(word.dropLast())ies"
            }
        } else {
            plural = "\(word)s"
        }
        return capitalized(plural)
    }

    /// A known shape of builder's line said the way a person notices it, else nil.
    static func rewritten(_ text: String) -> String? {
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
        if !UpdatedCardWordingFastPath.isEnglishCode(language) { return PlainChange(title: title, detail: detail?.isEmpty == false ? detail : nil) }
        let raw = strip(plainLine(P.prParen.replacingAll(in: title)))
        if raw.isEmpty { return nil }
        let plain = rewritten(raw)
        let readable = readableChange(raw).title
        let text = readable.isEmpty ? raw : readable
        if let plain { return PlainChange(title: plain) }
        if judged(raw).isInternal || isJargon(text) { return nil }
        let line = detail.map { trim(plainLine(P.refs.replacingAll(in: P.prParen.replacingAll(in: $0)))) } ?? ""
        return PlainChange(title: past ? pastTense(capitalized(text)) : capitalized(text),
                           detail: !line.isEmpty && !isJargon(line) ? capitalized(line) : nil)
    }

    static let pastForms: [String: String] = [
        "add": "Added", "fix": "Fixed", "keep": "Kept", "stop": "Stopped", "remove": "Removed", "restore": "Restored",
        "improve": "Improved", "change": "Changed", "rename": "Renamed", "reduce": "Reduced", "update": "Updated", "hide": "Hid",
        "move": "Moved", "allow": "Allowed", "enable": "Enabled", "support": "Added support for", "speed": "Sped",
    ]

    static func pastTense(_ text: String) -> String {
        guard let word = UpdatedCardWordingFastPath.leadingWord(text),
              let form = pastForms[word.lowercased()] else { return text }
        return form + text[word.endIndex...]
    }

    // MARK: Text helpers

    static func trim(_ text: String) -> String { UpdatedCardWordingFastPath.trim(text) }
    static func length(_ text: String) -> Int { text.utf16.count }
    static func lowerFirst(_ text: String) -> String { UpdatedCardWordingFastPath.lowerFirst(text) }
}
