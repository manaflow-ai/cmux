import Foundation

/// A pattern's source and options, compiled where it is used: plain values a static can hold (no shared
/// regex object). The card builds its words only when the update's highlights or notes change, never per
/// layout, so compiling there costs nothing a divider drag sees.
nonisolated struct WordingPattern: Sendable {
    let source: String
    let options: NSRegularExpression.Options

    init(_ pattern: String, _ options: NSRegularExpression.Options = []) {
        source = pattern
        self.options = options
    }

    var regex: NSRegularExpression? {
        let dict = Thread.current.threadDictionary
        let key = "cmux.wordingPattern.\(options.rawValue).\(source)"
        if let cached = dict[key] as? NSRegularExpression {
            return cached
        }
        guard let compiled = try? NSRegularExpression(pattern: source, options: options) else { return nil }
        dict[key] = compiled
        return compiled
    }

    static func whole(_ text: String) -> NSRange { NSRange(location: 0, length: (text as NSString).length) }

    func test(_ text: String) -> Bool { first(text) != nil }
    func first(_ text: String) -> NSTextCheckingResult? { regex?.firstMatch(in: text, range: Self.whole(text)) }
    func matches(_ text: String) -> [NSTextCheckingResult] { regex?.matches(in: text, range: Self.whole(text)) ?? [] }

    func group(_ match: NSTextCheckingResult, _ name: String, in text: String) -> String? {
        let range = match.range(withName: name)
        return range.location == NSNotFound ? nil : (text as NSString).substring(with: range)
    }

    func group(_ match: NSTextCheckingResult, _ index: Int, in text: String) -> String? {
        let range = match.range(at: index)
        return range.location == NSNotFound ? nil : (text as NSString).substring(with: range)
    }

    /// Every match replaced (JavaScript `replace` with a `g` pattern); `template` takes `$1`.
    func replacingAll(in text: String, with template: String = "") -> String {
        regex?.stringByReplacingMatches(in: text, range: Self.whole(text), withTemplate: template) ?? text
    }

    /// The first match replaced by `replacement`, literally (JavaScript `replace` without `g`).
    func replacingFirst(in text: String, with replacement: String = "") -> String {
        guard let match = first(text) else { return text }
        return (text as NSString).replacingCharacters(in: match.range, with: replacement)
    }

    /// `text` split at each match (JavaScript `split(regex)`).
    func split(_ text: String) -> [String] {
        let ns = text as NSString
        var out: [String] = []
        var start = 0
        for match in matches(text) {
            out.append(ns.substring(with: NSRange(location: start, length: match.range.location - start)))
            start = match.range.location + match.range.length
        }
        out.append(ns.substring(from: start))
        return out
    }
}

/// The patterns, each the TypeScript source's.
nonisolated enum P {
    static var i: NSRegularExpression.Options { .caseInsensitive }

    // areas.ts AREAS
    static var areaSidebar: WordingPattern { WordingPattern(#"\b(?:sidebar|workspace groups?)\b"#, i) }
    static var areaNewTab: WordingPattern { WordingPattern(#"\bnew tab\b"#, i) }
    static var areaComposer: WordingPattern { WordingPattern(#"\b(?:composer|dictation)\b"#, i) }
    static var areaCloud: WordingPattern { WordingPattern(#"\bcloud\b"#, i) }
    static var areaAgentChat: WordingPattern { WordingPattern(#"\b(?:agents?|agent chat|agent pane|transcript|chats?|sub-sessions?)\b"#, i) }
    static var areaHome: WordingPattern { WordingPattern(#"\b(?:home|chief)\b"#, i) }
    static var areaTabs: WordingPattern { WordingPattern(#"\b(?:tabs?|tab row)\b"#, i) }
    static var areaTerminal: WordingPattern { WordingPattern(#"\b(?:terminals?|shell|scrollback)\b"#, i) }
    static var areaBrowser: WordingPattern { WordingPattern(#"\bbrowser\b"#, i) }
    static var areaPalette: WordingPattern { WordingPattern(#"\b(?:command )?palette\b"#, i) }
    static var areaSettings: WordingPattern { WordingPattern(#"\bsettings?\b"#, i) }
    static var areaUpdates: WordingPattern { WordingPattern(#"\b(?:update card|updated card|restart to update|what's new|roll back)\b"#, i) }
    static var areaKeyboard: WordingPattern { WordingPattern(#"\b(?:shortcuts?|keys)\b"#, i) }
    static var areaPanes: WordingPattern { WordingPattern(#"\b(?:panes?|splits?)\b"#, i) }
    static var areaWindows: WordingPattern { WordingPattern(#"\bwindows?\b"#, i) }

    // updateSummary.ts
    static var plainWordStart: WordingPattern { WordingPattern(#"^[A-Z][a-z]*\s+[^A-Z\s]"#) }
    static var trailingDots: WordingPattern { WordingPattern(#"[\s.]+$"#) }

    // model.ts
    static var outerQuotes: WordingPattern { WordingPattern(#"^["'“‘«]+|["'”’»]+$"#) }
    static var endStops: WordingPattern { WordingPattern(#"[.!…\s]+$"#) }
    static var genericLine: WordingPattern { WordingPattern(#"^(?:fixes and improvements|this build brings fixes and improvements\b.*|maintenance and fixes)[.!]?$"#, i) }
    static var refTail: WordingPattern { WordingPattern(#"\s*\((?:[\w-]*#\d+|cx-[\w.]+)\)\s*$"#) }
    static var joiner: WordingPattern { WordingPattern(
        #"^(?:and|or|but|nor|so|its|their|his|her|which|that|who|whose|with|without|because|while|even|then|to|for|from|in|on|of|by|plus|via|after|before|when|if|unless|until|as|also|than|into|at)\b"#,
        i) }
    static var fragmentBrand: WordingPattern { WordingPattern(#"^(?:macOS|iOS|iPadOS|iCloud|iPhone|iPad)\b"#) }
    static var fragmentStart: WordingPattern { WordingPattern(#"^[\p{Ll}\p{N}()\[\]]"#) }
    static var sentenceEnd: WordingPattern { WordingPattern(#"[.!?。！？]$"#) }
    static var joinsWithSpace: WordingPattern { WordingPattern(#"^(?:\(|(?:so|because|while)\b)"#, i) }
    static var rowFixed: WordingPattern { WordingPattern(
        #"^(?:fix|fixes|fixed|repair|stop|stops)\b|\b(?:no longer|never|again|instead of|at once|not|(?:has|have|shows?|draws?|gets?) no)\b"#, i) }
    static var rowNew: WordingPattern { WordingPattern(#"^(?:add|adds|new|introduce|support|show|shows|star|let|lets|now|you can)\b"#, i) }
    static var leadingArticle: WordingPattern { WordingPattern(#"^(?:the|a|an)\s+"#) }
    static var curlySingle: WordingPattern { WordingPattern(#"[\x{2018}\x{2019}]"#) }
    static var whitespaceRun: WordingPattern { WordingPattern(#"\s+"#) }
    static var whitespaceOne: WordingPattern { WordingPattern(#"\s"#) }
    static var upperLetter: WordingPattern { WordingPattern(#"\p{Lu}"#) }
    static var prSuffix: WordingPattern { WordingPattern(#"\s*\(#\d+\)\s*$"#) }
    static var machineID: WordingPattern { WordingPattern(#"^(?:summary|appcast)-\d+$"#) }

    // readableChange.ts
    static var internalWords: WordingPattern { WordingPattern(
        #"\b(red|unit tests?|tests?|godfile|crash ratchet|baseline|index_subscript|int_conversion|lint|repin|re-pin|pin|"#
            + #"canary|fleet|review findings|move-only|ci|testbox|bisect|fixtures?|snapshot tests?|tree key|r2|ffi pin|budget|"#
            + #"isolated|wiring|socket|daemon|capabilit\w*|struct|type|owner|protocol|schema|sdk|refactor|smoke|acpmux|optchat-chief|"#
            + #"e2e|gallery|release notes?|publish\w*|pipeline|workflow|telemetry|crash reporting|exception reporting|benchmark|"#
            + #"frame budget|osc \d+|terminal host|seed|record\w*|nightly|headless|ffi|rust|regenerate|decode|renderer|texture|"#
            + #"machine code|scene captures?|policy log|host log|force unwrap|store intent|property model|false positive|inventory|"#
            + #"boundary|on the wire|debug reports?|dom events?|keybind actions?|main actor|shims?|"#
            + #"consumers?|metrics|review fixes|base reds?|feat-cmux-next|compile fix(?:es)?|byte limit|"#
            + #"fits the validator|validates? release headings|release[- ]notary|notes check|ad hoc builds?|superseded runs?|counted as failing)\b"#,
        i) }
    static var internalBackend: WordingPattern { WordingPattern(
        #"\b(?:postgres(?:ql)?|vitess|snapshot cutoff|env(?:ironment)? projection|projection (?:read|write|shadow)|provider allocations?|cloud-3|credential plumbing|credential recovery|keyring credentials)\b"#,
        i) }
    static var brands: WordingPattern { WordingPattern(
        #"\b(?:[Mm]acOS|[Ii]OS|[Ii]PadOS|[Ii]Cloud|[Ii]Phone|[Ii]Pad|GitHub|YouTube|SwiftUI|WebKit|JavaScript|TypeScript|ChatGPT|OpenAI)\b"#) }
    static var codeLike: WordingPattern { WordingPattern(
        #"`|\b[A-Za-z_]\w*\.[A-Za-z_]\w*\b|\w_\w|\w-v\d\b|\[cx-|\bcx-[a-z0-9]{3,}|\b[a-z]+[A-Z]\w*|\b[A-Z][a-z]+[A-Z]\w*|\b[A-Z]{2,}(?:-[A-Z]+)+\b|\{\w+\}"#) }
    static var toolName: WordingPattern { WordingPattern(
        #"(?<!\S)(?!(?:[a-z0-9]+-)*(?:to|by|of|and|in|the|a|an|on|for|or|at|with|up|not|per|one|two|three|four|five|six|seven|eight|nine|ten|cmd|command|shift|ctrl|control|alt|option|opt|fn|[a-z]|\d+)(?![a-z0-9]))[a-z][a-z0-9]*(?:-[a-z0-9]+){2,}(?=[\s,.;:!?)]|$)"#,
        i) }
    static var prNumber: WordingPattern { WordingPattern(#"(?<!\S)#(?:N|\d{3,})(?![\w-])"#) }
    static var squashRepair: WordingPattern { WordingPattern(#"\bsquash(?:ed)? (?:merge|commit)\b|\bsquash$"#, i) }
    static var conventional: WordingPattern { WordingPattern(#"^(?<type>[A-Za-z-]+)(?:\((?<scope>[^)]*)\))?!?:\s*(?<rest>.+)$"#) }
    static var label: WordingPattern { WordingPattern(#"^(?<area>[A-Za-z][\w-]*(?: [A-Za-z][\w-]*){0,2})(?:\((?<scope>[^)]*)\))?!?:\s+(?<rest>\S.*)$"#) }
    static var internalAreaShape: WordingPattern { WordingPattern(#"^(?:perf-[\w-]+|[\w-]+-(?:check|record|gate|bench|probe)|motion-record|review|gate|base-red)$"#, i) }
    static var areaPrefix: WordingPattern { WordingPattern(
        #"^(cmux-next(?: \w+){0,2}|cmuxnext|cmux next|acpmux|apps?|browser|gallery|release notes?|cx-[\w.]+|feed [\d.]+|cmux-tui)\s*:\s*"#, i) }
    static var refs: WordingPattern { WordingPattern(
        #"\s*\((?:[^()]*\bcx-[\w.]+[^()]*|[\p{L}\p{N}_-]*#\d+|red|review)\)|\s*\((?:[^()]*\b)?cx-[\w.]*$|\s*\([au]\d+(?:\s*[,/]\s*[au]?\d+)*\)"#, i) }
    static var workCodes: WordingPattern { WordingPattern(
        [
            #"^P[0-3](?:\s+[A-Z][A-Z0-9]*(?:-[A-Z0-9]+)*\b)+(?:\s+part\s+(?:\d+\s+of\s+\d+|[A-Z]?\d+[A-Z]?\d*))?\s*(?::\s*|$|(?=\())"#,
            #"\s*\((?=[^()]*\b(?:[A-Z]{2,}-)?[A-Z]{1,3}-?\d+[A-Z]?\d*\b)(?=[^()]*(?:\b[A-Z]{2,}\b[^()]*\b[A-Z]{2,}|\b[A-Z]{2,}-[A-Z]\d|\bpart\s))[^()]*\)"#,
            #"\s*\bpart\s+(?:\d+\s+of\s+\d+|[A-Z]\d+)\b"#,
        ].joined(separator: "|")) }
    static var cmuxArea: WordingPattern { WordingPattern(#"^cmux(?:[- ]?next)?(?:[ -][\w-]+){0,3}(?:\s*\+\s*[\w-]+)?\s*:\s+(?=\S)"#, i) }
    static var spaceBeforeStop: WordingPattern { WordingPattern(#" ([.,;:!?])"#) }
    static var productLabel: WordingPattern { WordingPattern(#"^(?:cmux[- ]?next|cmuxnext)\s*:\s*"#, i) }
    static var edgePunct: WordingPattern { WordingPattern(#"^[\s:;,—-]+|[\s:;,—-]+$"#) }
    static var leadingBrand: WordingPattern { WordingPattern(#"^(?:macOS|iOS|iPadOS|iCloud|iPhone|iPad)\b"#) }
    static var edgeDots: WordingPattern { WordingPattern(#"^[\s.]+|[\s.]+$"#) }
    static var mergeRevertBead: WordingPattern { WordingPattern(#"^(merge |revert |bead:)"#, i) }
    static var newVerb: WordingPattern { WordingPattern(#"^(add|adds|new|introduce|support|show)\b"#, i) }
    static var fixVerb: WordingPattern { WordingPattern(#"^(fix|fixes|repair|stop|keep)\b"#, i) }
    static var revert: WordingPattern { WordingPattern(#"^Revert "(.+)"(?:\s*\(#\d+\))?$"#) }
    static var clause: WordingPattern { WordingPattern(#",|;| —| - | \(| so | because | while "#) }
    static var dangling: WordingPattern { WordingPattern(#"\b(?:a|an|the|and|or|but|to|of|in|on|for|with|by|even|so|that|which|its|their)$"#, i) }
    static var trailingJoinPunct: WordingPattern { WordingPattern(#"[\s,;:—-]+$"#) }
    static var leadingJoinPunct: WordingPattern { WordingPattern(#"^[\s,;:—-]+"#) }
    static var wholeParen: WordingPattern { WordingPattern(#"^\((.*)\)$"#) }
    static var jargon: WordingPattern { WordingPattern(
        #"\b(?:gates?|targets?|first read|occlusion|pathspecs?|provenance|watchdogs?|evidence|pager|tunables?|rim|"#
            + #"wash|rhythm|rails?|coalesc\w*|bridges?|index(?:es|ed)?|cache[ds]?|caching|snapshots?|immutable|"#
            + #"normali[sz]ed|receipts?|lifecycle|persist\w*|daemons?|orphan|grace|respawn\w*|probes?|parity|diagnostics?|"#
            + #"stage log|hitch(?:es)?|frame check|gpu|measured|scans?|pushes|hydrat\w*|reconcil\w*|debounc\w*|"#
            + #"throttl\w*|seams?|carriers?|lanes?|ops|payloads?|endpoints?|handshakes?|idempotent\w*|mutex\w*|"#
            + #"regressions?|fallbacks?|plumbing|expectations?|keep-alive|insets?|spawn\w*|harness\w*|"#
            + #"verification|revisions?|superseded|redundant|inputs?|state (?:sync|machine)|re-?maps?|re-?runs?|"#
            + #"cells?|surfaces? (?:degraded|coverage)|coverage|tab strips?|traffic[- ]lights?|lays out|subject box|"#
            + #"(?:pre)?warm(?:s|ed|ing)?|spare (?:windows?|process\w*)|signals?|chunks?|idle moments)\b"#,
        i) }
    static var jargonCased: WordingPattern { WordingPattern(#"\bchrome\b"#) }
    static var uiNames: WordingPattern { WordingPattern(
        #"\b(?:VoiceOver|FaceTime|AirDrop|AirPlay|AirPods|TestFlight|QuickTime|QuickLook|FileVault|TouchID|FaceID|CarPlay|SharePlay|AppleScript)\b"#) }
    static var prParen: WordingPattern { WordingPattern(#"\s*\([^()]*#\d{2,}[^()]*\)"#) }
    static var builderVerb: WordingPattern { WordingPattern(
        #"^(?:avoid|expose|fail closed|refresh|release|stabili[sz]e|coalesce|index|cache|preserve|skip|carry|persist|drop|surface|paint|theme|respawn|align|wire|plumb|route|gate|hoist|inline|split out|extract|rename|bump|tune)\b"#,
        i) }
    static var timing: WordingPattern { WordingPattern(#"\b\d+(?:\.\d+)?\s?(?:ms|s|sec|seconds?)\b"#, i) }
    static var loadingLabel: WordingPattern { WordingPattern(#"["“]?\bloading(?:\.\.\.|…)["”]?"#, i) }
    static var clearer: WordingPattern { WordingPattern(#"\b(?:redesign\w*|rework\w*|rewrit\w*|clarif\w*|humani[sz]\w*|human|plain|clearer|readable)\b"#, i) }
    static var connection: WordingPattern { WordingPattern(#"\b(?:connection|connects?|connecting|reconnect\w*|offline)\b"#, i) }
    static var connectedThing: WordingPattern { WordingPattern(#"\b(Cloud|Remote|iPhone|iOS|SSH)\b"#, i) }
    static var redesign: WordingPattern { WordingPattern(#"^(?:redesign|rework|restyle|refresh the look of)\s+(.+)$"#, i) }
    static var possessiveLoading: WordingPattern { WordingPattern(#"^(?:the |a |an )?([\p{L} -]+?)['’]s\s+["“]?loading\b"#, i) }
    static var loadingWord: WordingPattern { WordingPattern(#"\bloading\b"#, i) }
    static var waitsOrFlash: WordingPattern { WordingPattern(#"\b(?:waits?|flash\w*|flicker\w*)\b"#, i) }
    static var quoted: WordingPattern { WordingPattern(#"["“][^"”]*["”]"#) }
    static var endsInS: WordingPattern { WordingPattern(#"s$"#, i) }
    static var consonantY: WordingPattern { WordingPattern(#"[^aeiou]y$"#, i) }
    static var englishCode: WordingPattern { WordingPattern(#"^en\b"#, i) }
    static var leadingWord: WordingPattern { WordingPattern(#"^([A-Za-z]+)\b"#) }
}
