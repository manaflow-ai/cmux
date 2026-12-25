import Foundation

/// A pattern compiled once at initialization (`NSRegularExpression` is immutable and `Sendable` once
/// compiled). Holding the compiled regex on `static let` entries avoids per-call string interpolation,
/// `threadDictionary` lookups, and per-thread ICU recompilation.
nonisolated struct WordingPattern: Sendable {
    let regex: NSRegularExpression?

    init(_ pattern: String, _ options: NSRegularExpression.Options = []) {
        regex = try? NSRegularExpression(pattern: pattern, options: options)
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
    static let areaSidebar = WordingPattern(#"\b(?:sidebar|workspace groups?)\b"#, i)
    static let areaNewTab = WordingPattern(#"\bnew tab\b"#, i)
    static let areaComposer = WordingPattern(#"\b(?:composer|dictation)\b"#, i)
    static let areaCloud = WordingPattern(#"\bcloud\b"#, i)
    static let areaAgentChat = WordingPattern(#"\b(?:agents?|agent chat|agent pane|transcript|chats?|sub-sessions?)\b"#, i)
    static let areaHome = WordingPattern(#"\b(?:home|chief)\b"#, i)
    static let areaTabs = WordingPattern(#"\b(?:tabs?|tab row)\b"#, i)
    static let areaTerminal = WordingPattern(#"\b(?:terminals?|shell|scrollback)\b"#, i)
    static let areaBrowser = WordingPattern(#"\bbrowser\b"#, i)
    static let areaPalette = WordingPattern(#"\b(?:command )?palette\b"#, i)
    static let areaSettings = WordingPattern(#"\bsettings?\b"#, i)
    static let areaUpdates = WordingPattern(#"\b(?:update card|updated card|restart to update|what's new|roll back)\b"#, i)
    static let areaKeyboard = WordingPattern(#"\b(?:shortcuts?|keys)\b"#, i)
    static let areaPanes = WordingPattern(#"\b(?:panes?|splits?)\b"#, i)
    static let areaWindows = WordingPattern(#"\bwindows?\b"#, i)

    // updateSummary.ts
    static let plainWordStart = WordingPattern(#"^[A-Z][a-z]*\s+[^A-Z\s]"#)
    static let trailingDots = WordingPattern(#"[\s.]+$"#)

    // model.ts
    static let outerQuotes = WordingPattern(#"^["'“‘«]+|["'”’»]+$"#)
    static let endStops = WordingPattern(#"[.!…\s]+$"#)
    static let genericLine = WordingPattern(#"^(?:fixes and improvements|this build brings fixes and improvements\b.*|maintenance and fixes)[.!]?$"#, i)
    static let refTail = WordingPattern(#"\s*\((?:[\w-]*#\d+|cx-[\w.]+)\)\s*$"#)
    static let joiner = WordingPattern(
        #"^(?:and|or|but|nor|so|its|their|his|her|which|that|who|whose|with|without|because|while|even|then|to|for|from|in|on|of|by|plus|via|after|before|when|if|unless|until|as|also|than|into|at)\b"#,
        i)
    static let fragmentBrand = WordingPattern(#"^(?:macOS|iOS|iPadOS|iCloud|iPhone|iPad)\b"#)
    static let fragmentStart = WordingPattern(#"^[\p{Ll}\p{N}()\[\]]"#)
    static let sentenceEnd = WordingPattern(#"[.!?。！？]$"#)
    static let joinsWithSpace = WordingPattern(#"^(?:\(|(?:so|because|while)\b)"#, i)
    static let rowFixed = WordingPattern(
        #"^(?:fix|fixes|fixed|repair|stop|stops)\b|\b(?:no longer|never|again|instead of|at once|not|(?:has|have|shows?|draws?|gets?) no)\b"#, i)
    static let rowNew = WordingPattern(#"^(?:add|adds|new|introduce|support|show|shows|star|let|lets|now|you can)\b"#, i)
    static let leadingArticle = WordingPattern(#"^(?:the|a|an)\s+"#)
    static let curlySingle = WordingPattern(#"[\x{2018}\x{2019}]"#)
    static let whitespaceRun = WordingPattern(#"\s+"#)
    static let whitespaceOne = WordingPattern(#"\s"#)
    static let upperLetter = WordingPattern(#"\p{Lu}"#)
    static let prSuffix = WordingPattern(#"\s*\(#\d+\)\s*$"#)
    static let machineID = WordingPattern(#"^(?:summary|appcast)-\d+$"#)

    // readableChange.ts
    static let internalWords = WordingPattern(
        #"\b(red|unit tests?|tests?|godfile|crash ratchet|baseline|index_subscript|int_conversion|lint|repin|re-pin|pin|"#
            + #"canary|fleet|review findings|move-only|ci|testbox|bisect|fixtures?|snapshot tests?|tree key|r2|ffi pin|budget|"#
            + #"isolated|wiring|socket|daemon|capabilit\w*|struct|type|owner|protocol|schema|sdk|refactor|smoke|acpmux|optchat-chief|"#
            + #"e2e|gallery|release notes?|publish\w*|pipeline|workflow|telemetry|crash reporting|exception reporting|benchmark|"#
            + #"frame budget|osc \d+|terminal host|seed|record\w*|nightly|headless|ffi|rust|regenerate|decode|renderer|texture|"#
            + #"machine code|scene captures?|policy log|host log|force unwrap|store intent|property model|false positive|inventory|"#
            + #"boundary|on the wire|debug reports?|dom events?|keybind actions?|main actor|shims?|"#
            + #"consumers?|metrics|review fixes|base reds?|feat-cmux-next|compile fix(?:es)?|byte limit|"#
            + #"fits the validator|validates? release headings|release[- ]notary|notes check|ad hoc builds?|superseded runs?|counted as failing)\b"#,
        i)
    static let internalBackend = WordingPattern(
        #"\b(?:postgres(?:ql)?|vitess|snapshot cutoff|env(?:ironment)? projection|projection (?:read|write|shadow)|provider allocations?|cloud-3|credential plumbing|credential recovery|keyring credentials)\b"#,
        i)
    static let brands = WordingPattern(
        #"\b(?:[Mm]acOS|[Ii]OS|[Ii]PadOS|[Ii]Cloud|[Ii]Phone|[Ii]Pad|GitHub|YouTube|SwiftUI|WebKit|JavaScript|TypeScript|ChatGPT|OpenAI)\b"#)
    static let codeLike = WordingPattern(
        #"`|\b[A-Za-z_]\w*\.[A-Za-z_]\w*\b|\w_\w|\w-v\d\b|\[cx-|\bcx-[a-z0-9]{3,}|\b[a-z]+[A-Z]\w*|\b[A-Z][a-z]+[A-Z]\w*|\b[A-Z]{2,}(?:-[A-Z]+)+\b|\{\w+\}"#)
    static let toolName = WordingPattern(
        #"(?<!\S)(?!(?:[a-z0-9]+-)*(?:to|by|of|and|in|the|a|an|on|for|or|at|with|up|not|per|one|two|three|four|five|six|seven|eight|nine|ten|cmd|command|shift|ctrl|control|alt|option|opt|fn|[a-z]|\d+)(?![a-z0-9]))[a-z][a-z0-9]*(?:-[a-z0-9]+){2,}(?=[\s,.;:!?)]|$)"#,
        i)
    static let prNumber = WordingPattern(#"(?<!\S)#(?:N|\d{3,})(?![\w-])"#)
    static let squashRepair = WordingPattern(#"\bsquash(?:ed)? (?:merge|commit)\b|\bsquash$"#, i)
    static let conventional = WordingPattern(#"^(?<type>[A-Za-z-]+)(?:\((?<scope>[^)]*)\))?!?:\s*(?<rest>.+)$"#)
    static let label = WordingPattern(#"^(?<area>[A-Za-z][\w-]*(?: [A-Za-z][\w-]*){0,2})(?:\((?<scope>[^)]*)\))?!?:\s+(?<rest>\S.*)$"#)
    static let internalAreaShape = WordingPattern(#"^(?:perf-[\w-]+|[\w-]+-(?:check|record|gate|bench|probe)|motion-record|review|gate|base-red)$"#, i)
    static let areaPrefix = WordingPattern(
        #"^(cmux-next(?: \w+){0,2}|cmuxnext|cmux next|acpmux|apps?|browser|gallery|release notes?|cx-[\w.]+|feed [\d.]+|cmux-tui)\s*:\s*"#, i)
    static let refs = WordingPattern(
        #"\s*\((?:[^()]*\bcx-[\w.]+[^()]*|[\p{L}\p{N}_-]*#\d+|red|review)\)|\s*\((?:[^()]*\b)?cx-[\w.]*$|\s*\([au]\d+(?:\s*[,/]\s*[au]?\d+)*\)"#, i)
    static let workCodes = WordingPattern(
        [
            #"^P[0-3](?:\s+[A-Z][A-Z0-9]*(?:-[A-Z0-9]+)*\b)+(?:\s+part\s+(?:\d+\s+of\s+\d+|[A-Z]?\d+[A-Z]?\d*))?\s*(?::\s*|$|(?=\())"#,
            #"\s*\((?=[^()]*\b(?:[A-Z]{2,}-)?[A-Z]{1,3}-?\d+[A-Z]?\d*\b)(?=[^()]*(?:\b[A-Z]{2,}\b[^()]*\b[A-Z]{2,}|\b[A-Z]{2,}-[A-Z]\d|\bpart\s))[^()]*\)"#,
            #"\s*\bpart\s+(?:\d+\s+of\s+\d+|[A-Z]\d+)\b"#,
        ].joined(separator: "|"))
    static let cmuxArea = WordingPattern(#"^cmux(?:[- ]?next)?(?:[ -][\w-]+){0,3}(?:\s*\+\s*[\w-]+)?\s*:\s+(?=\S)"#, i)
    static let spaceBeforeStop = WordingPattern(#" ([.,;:!?])"#)
    static let productLabel = WordingPattern(#"^(?:cmux[- ]?next|cmuxnext)\s*:\s*"#, i)
    static let edgePunct = WordingPattern(#"^[\s:;,—-]+|[\s:;,—-]+$"#)
    static let leadingBrand = WordingPattern(#"^(?:macOS|iOS|iPadOS|iCloud|iPhone|iPad)\b"#)
    static let edgeDots = WordingPattern(#"^[\s.]+|[\s.]+$"#)
    static let mergeRevertBead = WordingPattern(#"^(merge |revert |bead:)"#, i)
    static let newVerb = WordingPattern(#"^(add|adds|new|introduce|support|show)\b"#, i)
    static let fixVerb = WordingPattern(#"^(fix|fixes|repair|stop|keep)\b"#, i)
    static let revert = WordingPattern(#"^Revert "(.+)"(?:\s*\(#\d+\))?$"#)
    static let clause = WordingPattern(#",|;| —| - | \(| so | because | while "#)
    static let dangling = WordingPattern(#"\b(?:a|an|the|and|or|but|to|of|in|on|for|with|by|even|so|that|which|its|their)$"#, i)
    static let trailingJoinPunct = WordingPattern(#"[\s,;:—-]+$"#)
    static let leadingJoinPunct = WordingPattern(#"^[\s,;:—-]+"#)
    static let wholeParen = WordingPattern(#"^\((.*)\)$"#)
    static let jargon = WordingPattern(
        #"\b(?:gates?|targets?|first read|occlusion|pathspecs?|provenance|watchdogs?|evidence|pager|tunables?|rim|"#
            + #"wash|rhythm|rails?|coalesc\w*|bridges?|index(?:es|ed)?|cache[ds]?|caching|snapshots?|immutable|"#
            + #"normali[sz]ed|receipts?|lifecycle|persist\w*|daemons?|orphan|grace|respawn\w*|probes?|parity|diagnostics?|"#
            + #"stage log|hitch(?:es)?|frame check|gpu|measured|scans?|pushes|hydrat\w*|reconcil\w*|debounc\w*|"#
            + #"throttl\w*|seams?|carriers?|lanes?|ops|payloads?|endpoints?|handshakes?|idempotent\w*|mutex\w*|"#
            + #"regressions?|fallbacks?|plumbing|expectations?|keep-alive|insets?|spawn\w*|harness\w*|"#
            + #"verification|revisions?|superseded|redundant|inputs?|state (?:sync|machine)|re-?maps?|re-?runs?|"#
            + #"cells?|surfaces? (?:degraded|coverage)|coverage|tab strips?|traffic[- ]lights?|lays out|subject box|"#
            + #"(?:pre)?warm(?:s|ed|ing)?|spare (?:windows?|process\w*)|signals?|chunks?|idle moments)\b"#,
        i)
    static let jargonCased = WordingPattern(#"\bchrome\b"#)
    static let uiNames = WordingPattern(
        #"\b(?:VoiceOver|FaceTime|AirDrop|AirPlay|AirPods|TestFlight|QuickTime|QuickLook|FileVault|TouchID|FaceID|CarPlay|SharePlay|AppleScript)\b"#)
    static let prParen = WordingPattern(#"\s*\([^()]*#\d{2,}[^()]*\)"#)
    static let builderVerb = WordingPattern(
        #"^(?:avoid|expose|fail closed|refresh|release|stabili[sz]e|coalesce|index|cache|preserve|skip|carry|persist|drop|surface|paint|theme|respawn|align|wire|plumb|route|gate|hoist|inline|split out|extract|rename|bump|tune)\b"#,
        i)
    static let timing = WordingPattern(#"\b\d+(?:\.\d+)?\s?(?:ms|s|sec|seconds?)\b"#, i)
    static let loadingLabel = WordingPattern(#"["“]?\bloading(?:\.\.\.|…)["”]?"#, i)
    static let clearer = WordingPattern(#"\b(?:redesign\w*|rework\w*|rewrit\w*|clarif\w*|humani[sz]\w*|human|plain|clearer|readable)\b"#, i)
    static let connection = WordingPattern(#"\b(?:connection|connects?|connecting|reconnect\w*|offline)\b"#, i)
    static let connectedThing = WordingPattern(#"\b(Cloud|Remote|iPhone|iOS|SSH)\b"#, i)
    static let redesign = WordingPattern(#"^(?:redesign|rework|restyle|refresh the look of)\s+(.+)$"#, i)
    static let possessiveLoading = WordingPattern(#"^(?:the |a |an )?([\p{L} -]+?)['’]s\s+["“]?loading\b"#, i)
    static let loadingWord = WordingPattern(#"\bloading\b"#, i)
    static let waitsOrFlash = WordingPattern(#"\b(?:waits?|flash\w*|flicker\w*)\b"#, i)
    static let quoted = WordingPattern(#"["“][^"”]*["”]"#)
    static let endsInS = WordingPattern(#"s$"#, i)
    static let consonantY = WordingPattern(#"[^aeiou]y$"#, i)
    static let englishCode = WordingPattern(#"^en\b"#, i)
    static let leadingWord = WordingPattern(#"^([A-Za-z]+)\b"#)
}
