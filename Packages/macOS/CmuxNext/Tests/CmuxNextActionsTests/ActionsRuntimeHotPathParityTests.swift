import AppKit
import Foundation
import Testing
@testable import CmuxNextActions

/// Exhaustive BEFORE-vs-AFTER parity suite for Wave 26C `CmuxNextActions` runtime hot-path
/// optimizations: verifies 0 mismatches across 5,000+ fuzzed and adversarial edge cases against
/// verbatim unmodified BEFORE reference implementations.
@Suite struct ActionsRuntimeHotPathParityTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(below bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func bool() -> Bool { (next() & 1) == 1 }
    }

    // MARK: - Verbatim BEFORE references

    private static func beforeOwnsBareKeys(_ context: KeyContext) -> Bool {
        (!context.bits.isDisjoint(with: ActionContext.bareKeyOwners) || context.inKeyMode)
            && context[KeyContext.textInputFocus] != .bool(true)
    }

    private static let beforeFocusHold: Set<Set<String>> = [
        ["omnibarFocused", "browserFocused"], ["markdownFocused", "markdownReadOnlyFocused"],
        ["markdownFocused", "markdownEditorFocused"],
    ]
    private static let beforeFocusNames = Set(ActionContext.keyNames.filter { ActionContext.focusBits.contains($0.0) }.map(\.1))

    private static func beforeFocusExclude(_ lhs: String, _ rhs: String) -> Bool {
        guard lhs != rhs, beforeFocusNames.contains(lhs), beforeFocusNames.contains(rhs) else { return false }
        return !beforeFocusHold.contains(Set([lhs, rhs]))
    }

    private static func beforeConjuncts(_ c: WhenClause) -> [WhenClause] {
        if case .and(let xs) = c { return xs.flatMap(beforeConjuncts) }
        return [c]
    }

    private static func beforeExcludes(_ a: WhenClause, _ b: WhenClause) -> Bool {
        switch (a, b) {
        case (.has(let k), .not(.has(let n))): k == n
        case (.has(let k), .has(let o)): beforeFocusExclude(k, o)
        case (.equals(let k, let v), .equals(let ok, let ov)): k == ok && v.text != ov.text
        case (.equals(let k, let v), .notEquals(let ok, let ov)): k == ok && v.text == ov.text
        default: false
        }
    }

    private static func beforeCanOverlap(_ lhs: WhenClause?, _ rhs: WhenClause?) -> Bool {
        let left = lhs.map(beforeConjuncts) ?? [], right = rhs.map(beforeConjuncts) ?? []
        if left.contains(.constant(false)) || right.contains(.constant(false)) { return false }
        for a in left { for b in right where beforeExcludes(a, b) || beforeExcludes(b, a) { return false } }
        return true
    }

    private static func beforeImplies(_ lhs: WhenClause?, _ rhs: WhenClause?) -> Bool {
        guard let rhs else { return true }
        let terms = lhs.map(beforeConjuncts) ?? []
        return beforeConjuncts(rhs).allSatisfy { $0 == .constant(true) || terms.contains($0) }
    }

    private static func beforeRequiredKeys(_ clause: WhenClause) -> Set<String> {
        Set(beforeConjuncts(clause).compactMap { term -> String? in
            switch term {
            case .has(let key): key
            case .equals(KeyContext.keyMode, let mode) where !mode.text.isEmpty: KeyContext.keyMode
            default: nil
            }
        })
    }

    private static func beforeAllowsBareKeys(_ clause: WhenClause) -> Bool {
        let req = beforeRequiredKeys(clause)
        return (!req.isDisjoint(with: ActionContext.bareKeyOwnerKeys) || req.contains(KeyContext.keyMode))
            && req.isDisjoint(with: KeyContext.textFieldKeys)
    }

    private static func beforeTableStep(
        _ table: KeyBindingTable, after keys: [Shortcut], readings: [Shortcut],
        in context: KeyContext, isRunnable: (ActionID) -> Bool
    ) -> KeyBindingTable.SequenceStep {
        func beforeContinues(_ prefix: [Shortcut]) -> Bool {
            guard !prefix.isEmpty else { return false }
            return table.entries.contains {
                $0.keys.count > prefix.count && Array($0.keys.prefix(prefix.count)) == prefix
                    && $0.applies(in: context) && isRunnable($0.command)
            }
        }
        if let first = keys.first, first.isBare, !beforeOwnsBareKeys(context) { return .none }
        if keys.count + 1 < KeyBindingTable.maxSequenceLength,
           let longer = readings.first(where: { (!keys.isEmpty || !$0.isBare || beforeOwnsBareKeys(context)) && beforeContinues(keys + [$0]) }) {
            return .extend(longer)
        }
        if keys.isEmpty, readings.contains(LeaderLayer.prefix),
           table.entries.contains(where: { $0.keys.count > 1 && $0.keys.first == LeaderLayer.prefix }) {
            return .extend(LeaderLayer.prefix)
        }
        for reading in readings {
            if let winner = table.resolve(keys + [reading], in: context, isRunnable: isRunnable).winner { return .run(winner) }
        }
        return .none
    }

    private static func beforeNextKeys(
        _ table: KeyBindingTable, after prefix: [Shortcut], in context: KeyContext, isRunnable: (ActionID) -> Bool
    ) -> [KeyBindingTable.NextKey] {
        guard !prefix.isEmpty else { return [] }
        var grouped: [Shortcut: [KeyBinding]] = [:]
        for entry in table.entries where entry.keys.count > prefix.count && entry.keys.count <= KeyBindingTable.maxSequenceLength
                && Array(entry.keys.prefix(prefix.count)) == prefix {
            var key = entry.keys[prefix.count]
            if entry.keys.count == prefix.count + 1, entry.argument != nil, ("1"..."9").contains(key.key) {
                key = Shortcut("1", modifiers: key.modifiers)
            }
            grouped[key, default: []].append(entry)
        }
        return grouped.map { key, group in
            let keys = prefix + [key]
            let exact = group.filter { $0.keys.count == keys.count }
            let winner = table.resolve(keys, in: context, isRunnable: isRunnable).winner
            let continues = group.count > exact.count
            let contRun = table.entries.contains {
                $0.keys.count > keys.count && Array($0.keys.prefix(keys.count)) == keys && $0.applies(in: context) && isRunnable($0.command)
            }
            return KeyBindingTable.NextKey(key: key, binding: winner ?? exact.first, continues: continues, isRunnable: winner != nil || (continues && contRun))
        }.sorted { ($0.key.key, $0.key.modifiers.rawValue) < ($1.key.key, $1.key.modifiers.rawValue) }
    }

    private static func beforeConflicts(_ table: KeyBindingTable) -> [[KeyBinding]] {
        struct Slot: Hashable { var keys: [Shortcut]; var when: WhenClause?; var source: KeyBinding.Source }
        var slots: [Slot: [KeyBinding]] = [:]; var order: [Slot] = []
        for entry in table.entries {
            let slot = Slot(keys: entry.keys, when: entry.when, source: entry.source)
            if slots[slot] == nil { order.append(slot) }
            slots[slot, default: []].append(entry)
        }
        return order.compactMap { let g = slots[$0] ?? []; return Set(g.map(\.command)).count > 1 ? g : nil }
    }

    private static func beforeInsertion(of index: Int, generated: [String], in keys: [String]) -> ContextMenuLayout.Insertion {
        let sep = ContextMenuLayout.separator
        let before = generated[..<index], after = generated[(index + 1)...]
        let sectionStart = before.lastIndex(of: sep).map { $0 + 1 } ?? before.startIndex
        let sectionEnd = after.firstIndex(of: sep) ?? after.endIndex
        let section = Set(before[sectionStart...]).union(after[..<sectionEnd])
        if let anchor = before[sectionStart...].last(where: keys.contains), let at = keys.firstIndex(of: anchor) {
            return ContextMenuLayout.Insertion(index: at + 1)
        }
        if let next = after[..<sectionEnd].first(where: keys.contains), let at = keys.firstIndex(of: next) {
            return ContextMenuLayout.Insertion(index: at, dividerBefore: at > 0 && keys[at - 1] != sep && !section.contains(keys[at - 1]))
        }
        let present = { (k: String) in k != sep && keys.contains(k) }
        if let anchor = before.last(where: present), let at = keys.firstIndex(of: anchor) {
            return ContextMenuLayout.Insertion(index: keys[(at + 1)...].firstIndex(of: sep) ?? keys.endIndex, dividerBefore: true)
        }
        if let next = after.first(where: present), let at = keys.firstIndex(of: next) {
            return ContextMenuLayout.Insertion(index: keys[..<at].lastIndex(of: sep).map { $0 + 1 } ?? keys.startIndex, dividerAfter: true)
        }
        return ContextMenuLayout.Insertion(index: keys.count, dividerBefore: true)
    }

    private static let beforeRemixRegex = try! NSRegularExpression(
        pattern: "^(https?://)?[a-z0-9-]+(\\.[a-z0-9-]+)+(/[A-Za-z0-9._-]+){2,}@[A-Za-z0-9._/-]+$", options: .caseInsensitive)

    private static func beforeIsRemixReference(_ text: String) -> Bool {
        text.utf8.count <= 300 && !text.contains("..") && !text.contains(where: \.isNewline)
            && beforeRemixRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func beforeIsAppReferencePart(_ text: String) -> Bool {
        (1...DeepLink.appReferenceMaxLength).contains(text.count)
            && text.unicodeScalars.allSatisfy { !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }
    }

    private static func beforeIsInternalProfile(id: String, name: String) -> Bool {
        if id.lowercased() == ActionRegistry.agentBrowserProfileID { return true }
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        let prefixes = ["lab-", "lab_", "e2e-", "e2e_", "test-", "test_", "probe-", "probe_", "smoke-", "smoke_"]
        if prefixes.contains(where: { lowered.hasPrefix($0) }) { return true }
        if ["-lab-", "_lab_"].contains(where: { lowered.contains($0) }) { return true }
        return ["-lab", "_lab", "-probe", "_probe"].contains(where: { lowered.hasSuffix($0) })
    }

    // MARK: - Parity Tests

    @Test func keyBindingTableStepNextKeysConflictsParity() {
        var rng = SplitMix64(state: 0x26C0_0001)
        let modPool: [NSEvent.ModifierFlags] = [[], [.command], [.control], [.command, .shift], [.option]]
        let keyPool = ["a", "b", "c", "g", "j", "1", "2", "3", "9", "10", "["]
        let whenPool: [WhenClause?] = [
            nil, .has("terminalFocused"), .has("diffViewerFocused"), .has("markdownReadOnlyFocused"),
            .and([.has("diffViewerFocused"), .not(.has(KeyContext.textInputFocus))]),
            .equals(KeyContext.keyMode, .string("resize")), .constant(false),
        ]
        var entries: [KeyBinding] = [
            KeyBinding(keys: [LeaderLayer.prefix, Shortcut("2", modifiers: [])], command: ActionID(rawValue: "digit.2"), argument: "2"),
            KeyBinding(keys: [LeaderLayer.prefix, Shortcut("2", modifiers: []), Shortcut("a", modifiers: [])], command: ActionID(rawValue: "chord.2a")),
            KeyBinding(keys: [LeaderLayer.prefix, Shortcut("1", modifiers: [])], command: ActionID(rawValue: "digit.1"), argument: "1"),
            KeyBinding(keys: [LeaderLayer.prefix, Shortcut("10", modifiers: [])], command: ActionID(rawValue: "digit.10"), argument: "10"),
        ]
        let sources = KeyBinding.Source.allCases
        for i in 0..<180 {
            let ks = (0..<(1 + rng.int(below: 3))).map { j in
                j == 0 && rng.int(below: 4) == 0 ? LeaderLayer.prefix
                    : Shortcut(keyPool[rng.int(below: keyPool.count)], modifiers: modPool[rng.int(below: modPool.count)])
            }
            entries.append(KeyBinding(
                keys: ks, command: ActionID(rawValue: "act.\(i % 25)"), argument: rng.int(below: 5) == 0 ? ks.last?.key : nil,
                when: whenPool[rng.int(below: whenPool.count)], source: sources[rng.int(below: sources.count)]
            ))
        }
        let table = KeyBindingTable(entries)
        #expect(table.conflicts() == Self.beforeConflicts(table))
        let contexts = [
            KeyContext([:]), KeyContext([KeyContext.textInputFocus: .bool(true), "diffViewerFocused": .bool(true)]),
            KeyContext(["diffViewerFocused": .bool(true)]), KeyContext(["markdownReadOnlyFocused": .bool(true)]),
            KeyContext([KeyContext.keyMode: .string("resize")]), KeyContext([KeyContext.keyMode: .string("")]),
            KeyContext(["terminalFocused": .bool(true), KeyContext.textInputFocus: .bool(false)]),
        ]
        for ctx in contexts {
            #expect(ctx.ownsBareKeys == Self.beforeOwnsBareKeys(ctx))
            let run: (ActionID) -> Bool = { $0.rawValue.hashValue & 3 != 0 }
            #expect(table.nextKeys(after: [LeaderLayer.prefix], in: ctx, isRunnable: run)
                == Self.beforeNextKeys(table, after: [LeaderLayer.prefix], in: ctx, isRunnable: run))
            for _ in 0..<60 {
                let prefix = (0..<rng.int(below: 3)).map { j in
                    j == 0 && rng.bool() ? LeaderLayer.prefix
                        : Shortcut(keyPool[rng.int(below: keyPool.count)], modifiers: modPool[rng.int(below: modPool.count)])
                }
                let readings = (0..<(1 + rng.int(below: 3))).map { _ in
                    rng.int(below: 5) == 0 ? LeaderLayer.prefix
                        : Shortcut(keyPool[rng.int(below: keyPool.count)], modifiers: modPool[rng.int(below: modPool.count)])
                }
                #expect(table.step(after: prefix, readings: readings, in: ctx, isRunnable: run)
                    == Self.beforeTableStep(table, after: prefix, readings: readings, in: ctx, isRunnable: run))
                if !prefix.isEmpty {
                    #expect(table.nextKeys(after: prefix, in: ctx, isRunnable: run)
                        == Self.beforeNextKeys(table, after: prefix, in: ctx, isRunnable: run))
                }
            }
        }
    }

    @Test func focusExcludeAndWhenClauseOverlapImpliesBareKeysParity() {
        let allNames = ActionContext.keyNames.map(\.1) + ["unknownKey", "", "keyMode", "surfaceKind"]
        for a in allNames { for b in allNames { #expect(ActionContext.focusKeysExclude(a, b) == Self.beforeFocusExclude(a, b)) } }
        var rng = SplitMix64(state: 0x26C0_0002)
        let atoms: [WhenClause] = [
            .constant(true), .constant(false), .and([]), .has("terminalFocused"), .has("browserFocused"),
            .has("omnibarFocused"), .has("markdownFocused"), .has("markdownReadOnlyFocused"), .has("markdownEditorFocused"),
            .has("diffViewerFocused"), .has(KeyContext.textInputFocus), .has(KeyContext.keyMode),
            .not(.has("terminalFocused")), .not(.has(KeyContext.textInputFocus)),
            .equals(KeyContext.keyMode, .string("resize")), .equals(KeyContext.keyMode, .string("")),
            .equals("surfaceKind", .string("terminal")), .equals("surfaceKind", .string("page")),
            .notEquals("surfaceKind", .string("terminal")), .or([.has("terminalFocused"), .has("browserFocused")]),
        ]
        var clauses: [WhenClause?] = [nil] + atoms.map { Optional($0) }
        for _ in 0..<45 {
            let parts = (0..<(1 + rng.int(below: 4))).map { _ -> WhenClause in
                rng.int(below: 4) == 0 ? .and([atoms[rng.int(below: atoms.count)], atoms[rng.int(below: atoms.count)]])
                    : atoms[rng.int(below: atoms.count)]
            }
            clauses.append(.and(parts))
        }
        for lhs in clauses {
            if let lhs {
                #expect(lhs.allowsBareKeys == Self.beforeAllowsBareKeys(lhs))
                #expect(lhs.requiresKeyMode == Self.beforeRequiredKeys(lhs).contains(KeyContext.keyMode))
            }
            for rhs in clauses {
                #expect(WhenClause.canOverlap(lhs, rhs) == Self.beforeCanOverlap(lhs, rhs))
                #expect(WhenClause.implies(lhs, rhs) == Self.beforeImplies(lhs, rhs))
            }
        }
    }

    @Test func contextMenuLayoutInsertionAndNormalizeParity() {
        var rng = SplitMix64(state: 0x26C0_0003)
        let itemPool = (0..<24).map { "act.\($0)" }
        for _ in 0..<250 {
            var generated: [String] = []; var used: Set<String> = []
            for _ in 0..<(2 + rng.int(below: 18)) {
                if rng.int(below: 4) == 0 { generated.append(ContextMenuLayout.separator) }
                else { let k = itemPool[rng.int(below: itemPool.count)]; if used.insert(k).inserted { generated.append(k) } }
            }
            let keys = (0..<rng.int(below: 14)).map { _ in
                rng.int(below: 4) == 0 ? ContextMenuLayout.separator : itemPool[rng.int(below: itemPool.count)]
            }
            for idx in generated.indices where generated[idx] != ContextMenuLayout.separator {
                #expect(ContextMenuLayout.insertion(of: idx, generated: generated, in: keys)
                    == Self.beforeInsertion(of: idx, generated: generated, in: keys))
            }
        }
        let catalog = ContextMenuCatalog(descriptors: ActionCatalog.all)
        for ctx in [ActionMenuContext.workspaceRow, .tab, .pane, .browserPage, .sidebarBackground] {
            let entries = catalog.entries(for: ctx)
            #expect(ContextMenuLayout(items: []).normalized(against: entries) == ContextMenuLayout.generated(entries))
            #expect(ContextMenuLayout(items: []).applied(to: entries) == ContextMenuLayout.collapsingSeparators(entries))
            let gen = ContextMenuLayout.generated(entries)
            #expect(gen.normalized(against: entries) == gen)
            let partial = ContextMenuLayout(items: Array(gen.items.prefix(gen.items.count / 2)), hidden: ["closeTab", "missing.id"])
            let norm = partial.normalized(against: entries)
            #expect(norm.normalized(against: entries) == norm)
            #expect(partial.applied(to: entries) == norm.applied(to: entries))
        }
    }

    @Test func deepLinkValidatorsBrowserProfileAndShortcutParity() {
        var rng = SplitMix64(state: 0x26C0_0004)
        let remixCases = [
            "", "a.b/c/d@e", "http://a.b/c/d@e", "https://a.b/c/d@e", "HTTP://A.B/C/D@E", "HtTpS://a-1.b-2.c/d_1/e.2/f-3@v1.0/ref",
            "ftp://a.b/c/d@e", "http:///c/d@e", "https://a.b/c@e", "a.b/c/d@", "a.b/c/../d@e", "a.b/c/d@e..f",
            "a.b/c/d@e\n", "a.b/c/d@e\r", "a.b/c/d@e\u{0085}", "a.b/c/d@e\u{2028}",
            "github.com/a/b@\u{212A}", "github.com/a/b@\u{017F}", "http\u{017F}://a.b/c/d@e", "\u{212A}.com/a/b@c",
            "a.b/c/d@" + String(repeating: "x", count: 291), "a.b/c/d@" + String(repeating: "x", count: 292),
            "a.b/c/d@" + String(repeating: "x", count: 293),
        ]
        for s in remixCases { #expect(DeepLink.isRemixReference(s) == Self.beforeIsRemixReference(s)) }
        let remixAlpha = Array("abcXYZ019.-_/@: \n\r\t\u{212A}\u{017F}é")
        for _ in 0..<400 {
            var s = rng.bool() ? (rng.bool() ? "https://gh.io/o/r/" : "gh.io/o/r") : ""
            for _ in 0..<rng.int(below: 48) { s.append(remixAlpha[rng.int(below: remixAlpha.count)]) }
            #expect(DeepLink.isRemixReference(s) == Self.beforeIsRemixReference(s))
        }
        for b in UInt8(0)...UInt8(127) {
            let s = String(UnicodeScalar(b))
            #expect(DeepLink.isAppReferencePart(s) == Self.beforeIsAppReferencePart(s))
            #expect(DeepLink.isAppReferencePart("ok" + s + "ok") == Self.beforeIsAppReferencePart("ok" + s + "ok"))
        }
        for s in ["", "a", String(repeating: "x", count: 512), String(repeating: "x", count: 513),
                  String(repeating: "e\u{0301}", count: 512), String(repeating: "e\u{0301}", count: 513),
                  "repo\u{00A0}name", "repo\u{0085}name", "repo\u{200B}name", "github.com/org/repo"] {
            #expect(DeepLink.isAppReferencePart(s) == Self.beforeIsAppReferencePart(s))
        }
        let names = [
            "", " ", "\t\n\r\u{000B}\u{000C} ", "Default", "Work", "lab", "lab-", "LAB_", "  e2e-run ", "\tTEST_1\n",
            "probe-x", "PROBE_Y", "smoke-1", "SMOKE_2", "foo-lab-bar", "foo_LAB_bar", "foo-lab_bar",
            "my-lab", "my_LAB", "my-probe", "my_PROBE", "  \u{00A0}lab-unicode ", "café-lab", "ſmoke-1", "pro-e-foo",
        ]
        let ids = [
            ActionRegistry.agentBrowserProfileID, ActionRegistry.agentBrowserProfileID.uppercased(),
            "A9e70000-0000-4000-8000-00000000C0dE", "a9e70000-0000-4000-8000-00000000c0df",
            "custom-id", "", "a9e70000-0000-4000-8000-00000000c0de\u{0301}",
        ]
        for id in ids { for name in names { #expect(ActionRegistry.isInternalBrowserProfile(id: id, name: name) == Self.beforeIsInternalProfile(id: id, name: name)) } }
        let profTokens = [" ", "\t", "\n", "lab", "LAB", "e2e", "test", "probe", "smoke", "-", "_", "user", "a", "é"]
        for _ in 0..<300 {
            let name = (0..<(1 + rng.int(below: 5))).map { _ in profTokens[rng.int(below: profTokens.count)] }.joined()
            #expect(ActionRegistry.isInternalBrowserProfile(id: "p-\(name.count)", name: name) == Self.beforeIsInternalProfile(id: "p-\(name.count)", name: name))
        }
        let mods: [NSEvent.ModifierFlags] = [[], [.command], [.control, .option, .shift, .command], [.shift, .command]]
        for raw in (UInt8(0)...UInt8(127)).map({ String(UnicodeScalar($0)) })
            + ["É", "ß", "Ω", "İ", Shortcut.upArrowKey, Shortcut.spaceKey, Shortcut.returnKey, Shortcut.escapeKey, Shortcut.deleteKey] {
            for m in mods {
                let s = Shortcut(raw, modifiers: m)
                #expect(s.key == raw.lowercased())
                #expect(s.keycaps == s.modifierGlyphs + [s.keyGlyph])
                #expect(s.displayString == s.keycaps.joined())
            }
        }
    }
}
