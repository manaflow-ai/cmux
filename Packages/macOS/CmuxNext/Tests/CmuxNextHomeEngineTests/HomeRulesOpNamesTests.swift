import CmuxNextHomeModel
import Foundation
import Testing

/// Every home rules op the app's Swift names exists in the linked cmux-app-ffi.
///
/// An op the library does not know answers `CMUX_HOME_ERR_UNKNOWN_OP`: debug builds stop on it
/// (the rule wrappers assert) and release builds silently answer a fallback. Launch reaches such
/// ops: Home's Chief tab asked for `chiefs_tab` without its `cloud.` area (#59517), and the app
/// stopped at launch. ChiefRules now takes a typed op (HostedChiefRulesOpsTests checks it); the
/// other callers still take a string. So this reads every op name the CmuxNext sources pass to a
/// string caller, puts before it the area that caller's own body adds (read from the wrapper,
/// never assumed here), and checks the full name against `ops.list` of the library the tests
/// link: a wrong name, a wrapper that drops its area or a pin that predates the op fails here,
/// before any launch. A new caller that forwards a name fails ``everyWrapperIsChecked()``.
@Suite struct HomeRulesOpNamesTests {
    /// A caller of the home rules: how a call names its op, and the wrapper whose body says what
    /// it puts before that name (nil: `HomeRules` itself, which adds nothing).
    struct Caller {
        /// Matches the call up to its first argument's opening quote.
        var call: String
        /// Matches the wrapper's declaration line.
        var declaration: String?
    }

    static let callers: [Caller] = [
        Caller(call: #"\bHomeRules\.call(?:JSON)?\("#, declaration: nil),
        Caller(call: #"\bHomeEngineRules\.call\("#, declaration: #"struct HomeEngineRules\b"#),
        Caller(call: #"\bwelcomeRule\("#, declaration: #"func welcomeRule<"#),
        Caller(call: #"\bdockRule\("#, declaration: #"func dockRule<"#),
        Caller(call: #"\bHomeChiefRenameFailure\.ruled\("#, declaration: #"static func ruled\("#),
        // The instance calls add `chief_home.`; the static `rule` (#69461) takes a full name.
        Caller(call: #"\bChiefHomeRules\(\)\.call(?:JSON)?\("#, declaration: #"package func call<In: Encodable, Out: Decodable>\(_ name: String, _ input: In\) throws"#),
        Caller(call: #"\bChiefHomeRules\.rule\("#, declaration: #"package static func rule<In: Encodable, Out: Decodable>\(_ op"#),
        Caller(call: #"\bSidebarRules\.call\("#, declaration: #"enum SidebarRules\b"#),
        Caller(call: #"\bSelf\.timing\("#, declaration: #"static func timing\(_ op: String"#),
        Caller(call: #"\bcomposeRule\("#, declaration: #"static func composeRule\(_ name"#),
        Caller(call: #"\bnamedRule\("#, declaration: #"static func namedRule\(_ op"#),
        Caller(call: #"\bsourceRule\("#, declaration: #"static func sourceRule<"#),
        Caller(call: #"\bHomeInboxRules\(\)\.call\("#, declaration: #"struct HomeInboxRules\b"#),
        Caller(call: #"\bHomeComposeRules\(\)\.call\("#, declaration: #"struct HomeComposeRules\b"#),
        Caller(call: #"\bmappingRule\("#, declaration: #"func mappingRule<"#),
    ]

    /// The files that call the home rules with a name they were given (a wrapper). A new wrapper
    /// goes here and into ``callers``, so the names its callers pass are checked. HostedChiefRules
    /// forwards `ChiefRules.Op.path`, a typed op that HostedChiefRulesOpsTests checks.
    static let wrappers: Set<String> = [
        "CmuxNextChiefViews/WelcomeRule.swift",
        "CmuxNextAgentLanes/ChiefSidebar.swift",
        "CmuxNextHomeEngine/ChiefHome.swift",
        "CmuxNextHomeEngine/GitHubAppLease.swift",
        "CmuxNextHomeEngine/HomeDirectoryRules.swift",
        "CmuxNextHomeEngine/HomeGroupActionsRules.swift",
        "CmuxNextHomeEngine/HomeInboxSourceRules.swift",
        "CmuxNextHomeEngine/DockRule.swift",
        "CmuxNextHomeEngine/HomeChiefNames.swift",
        "CmuxNextHomeEngine/HomeCoreMapping+Rules.swift",
        "CmuxNextHomeEngine/WelcomeRule.swift",
        "CmuxNextHomeModel/Conversations/HomeComposeRules.swift",
        "CmuxNextHomeModel/Conversations/HomeInboxRules.swift",
        "CmuxNextHomeModel/WelcomeRule.swift",
        "CmuxNextHostedChief/HostedChiefRules.swift",
    ]

    /// A call that hands the home rules a name it was given: `HomeRules.call(op`, `"area." + name`,
    /// `"area.\(name)"` or `area + name` (a constant of the wrapper's); an area may end in a name prefix
    /// (`"inbox.source_\(name)"`). Group 1 is the callee, group
    /// 2 or 3 the area it adds as a literal, group 4 the constant that holds it.
    static let forward = #"\b(HomeRules|HomeEngineRules)\.call(?:JSON)?\(\s*(?:"([a-z_]+\.[a-z_]*)"\s*\+\s*|"([a-z_]+\.[a-z_]*)\\\(|([A-Za-z_]\w*)\s*\+\s*)?[a-z]\w*"#

    /// The literal first argument of a call (no interpolation, followed by `,` or `)`).
    static let literal = #"\s*"([^"\\]+)"\s*[,)]"#

    static var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    /// Each Swift file under Sources, by its path below Sources.
    static func swiftFiles() throws -> [(path: String, text: String)] {
        let root = sources.standardizedFileURL.path + "/"
        guard let walk = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) else { return [] }
        var files: [(String, String)] = []
        for case let url as URL in walk where url.pathExtension == "swift" {
            files.append((String(url.standardizedFileURL.path.dropFirst(root.count)), try String(contentsOf: url, encoding: .utf8)))
        }
        return files
    }

    /// Each match's groups (empty string for a group that did not take part).
    static func matches(_ pattern: String, in text: String) throws -> [[String]] {
        let regex = try NSRegularExpression(pattern: pattern)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }
    }

    /// The text of the declaration `declaration` matches: its line to the `}` at its indent.
    static func body(of declaration: String, in text: String) throws -> String? {
        let lines = text.components(separatedBy: "\n")
        let regex = try NSRegularExpression(pattern: declaration)
        guard let start = lines.firstIndex(where: { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) else { return nil }
        let indent = String(lines[start].prefix { $0 == " " })
        let end = lines[(start + 1)...].firstIndex { $0.hasPrefix(indent + "}") } ?? lines.count - 1
        return lines[start...end].joined(separator: "\n")
    }

    /// What `caller` puts before the names it is given, read from its declarations (each module
    /// that declares one); nil when no declaration forwards a name to the home rules.
    static func areas(of caller: Caller, in files: [(path: String, text: String)]) throws -> Set<String>? {
        guard let declaration = caller.declaration else { return [""] }
        var areas: Set<String> = []
        for file in files {
            guard let body = try body(of: declaration, in: file.text) else { continue }
            for groups in try matches(forward, in: body) {
                var own = groups[2] + groups[3]
                if !groups[4].isEmpty {
                    // The constant's value: `let area = "cloud."` in the wrapper (nil: not a literal).
                    let value = try matches(#"\blet\s+"# + groups[4] + #"\s*(?::\s*String\s*)?=\s*"([a-z_]+\.)""#, in: body)
                    guard let literal = value.first?[1] else { return nil }
                    own = literal
                }
                let callee = groups[1] == "HomeRules" ? [""] : try Self.areas(of: callers[1], in: files) ?? []
                areas.formUnion(callee.map { own + $0 })
            }
        }
        return areas.isEmpty ? nil : areas
    }

    /// Every op name the app's Swift passes to a home rules caller, with the files that name it.
    static func namedOps() throws -> [String: Set<String>] {
        let files = try Self.swiftFiles()
        var named: [String: Set<String>] = [:]
        var silent: [String] = []
        for caller in Self.callers {
            let areas = try #require(try Self.areas(of: caller, in: files), "no declaration of \(caller.call) forwards a name to the home rules")
            #expect(areas.count == 1, "\(caller.call) adds different areas in different modules: \(areas.sorted())")
            var found = 0
            for file in files {
                for groups in try Self.matches(caller.call + Self.literal, in: file.text) {
                    for area in areas { named[area + groups[1], default: []].insert(file.path) }
                    found += 1
                }
            }
            // HomeEngineRules only forwards ChiefRules' typed ops; every other caller has literal calls.
            if found == 0, caller.declaration != #"struct HomeEngineRules\b"# { silent.append(caller.call) }
        }
        // The scan still reads real calls: a caller none of whose calls match has changed shape.
        #expect(silent.isEmpty, "callers whose calls the scan no longer finds (update its pattern): \(silent)")
        #expect(named.count > 100, "the scan found only \(named.count) op names")
        return named
    }

    @Test func everyOpTheAppNamesIsInTheLinkedRules() throws {
        let known = Set(try HomeRules.call("ops.list", HomeRules.Empty()) as [String])
        let named = try Self.namedOps()
        let unknown = named.keys.filter { !known.contains($0) }.sorted()
        let report = unknown.map { "\($0) (\(named[$0, default: []].sorted().joined(separator: ", ")))" }.joined(separator: "; ")
        #expect(unknown.isEmpty, "ops the linked home rules do not know: \(report)")
    }

    /// RFD 0226 piece 2: each op's cost class is declared once, in the Rust op table, and `ops.classes`
    /// answers it. Every caller here is synchronous, so none may name a `blocking` op (that op's wrapper is
    /// `async` and `nonisolated`, and calling it from main does not compile): a blocking op goes through
    /// `ChiefHomeRules().callBlocking`, and every op named there is a known `blocking` op.
    @Test func noSynchronousCallerNamesABlockingOp() throws {
        let classes = try HomeRules.call("ops.classes", HomeRules.Empty()) as [String: String]
        let known = Set(try HomeRules.call("ops.list", HomeRules.Empty()) as [String])
        #expect(Set(classes.keys) == known, "ops.classes and ops.list disagree")
        #expect(Set(classes.values).isSubset(of: ["constant", "derived", "blocking"]), "\(Set(classes.values))")
        let blocking = try Self.namedOps().keys.filter { classes[$0] == "blocking" }.sorted()
        #expect(blocking.isEmpty, "blocking ops called synchronously (give each an async, nonisolated wrapper): \(blocking)")

        var offActor: [String: Set<String>] = [:]
        for file in try Self.swiftFiles() {
            for groups in try Self.matches(#"\bChiefHomeRules\(\)\.callBlocking\("# + Self.literal, in: file.text) {
                offActor["chief_home." + groups[1], default: []].insert(file.path)
            }
        }
        #expect(!offActor.isEmpty, "the scan found no ChiefHomeRules().callBlocking call (update its pattern)")
        let notBlocking = offActor.keys.filter { classes[$0] != "blocking" }.sorted()
        #expect(notBlocking.isEmpty, "ops called through callBlocking that ops.classes does not class as blocking: \(notBlocking)")
    }

    @Test func everyWrapperIsChecked() throws {
        // A call whose name is not one literal: a wrapper passing its caller's name through.
        let passThrough = #"\b(?:HomeRules\.call(?:JSON)?|HomeEngineRules\.call)\((?!\s*"[^"\\]+"\s*[,)])"#
        var found: Set<String> = []
        for file in try Self.swiftFiles() {
            if try !Self.matches(passThrough, in: file.text).isEmpty { found.insert(file.path) }
        }
        let unregistered = found.subtracting(Self.wrappers).sorted()
        #expect(unregistered.isEmpty, "home rules wrappers whose op names nothing checks (add each to callers and wrappers): \(unregistered)")
    }
}
