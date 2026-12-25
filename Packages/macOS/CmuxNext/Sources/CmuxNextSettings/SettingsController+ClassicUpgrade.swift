public import Foundation
public import os

/// What a person updating from classic cmux keeps by default (Austin 2026-12-16: "they are automatically defaulted to
/// terminal first and all of the shortcuts from cmux classic (that we still have in cmux next) are migrated over"):
/// terminal-first tabs, and classic's default key for each action cmux NEXT gave another default. Shortcuts the person
/// recorded in classic come over separately (`ClassicShortcutImport`) and win: classic's defaults wait until it ran.
public nonisolated struct ClassicUpgradeDefaults {
    public nonisolated init() {}
    /// Set in the app's defaults once terminal-first was written, so a person who picks the GUI style keeps it.
    public static let terminalAppliedKey = "classicUpgradeTerminalApplied"
    /// Set once classic's default keys were written, after the classic shortcut import ran.
    public static let appliedKey = "classicUpgradeDefaultsApplied"

    /// One classic default key: `actionID` gets `key` back; `takesFrom`, the NEXT action that holds that key
    /// everywhere, gives it up (unbound, unless an earlier row moved it to its own classic key). Both go in together
    /// or not at all.
    public nonisolated struct Key: Sendable, Equatable {
        public let actionID: String
        public let key: String
        public let takesFrom: String?

        public init(_ actionID: String, _ key: String, takesFrom: String? = nil) {
            (self.actionID, self.key, self.takesFrom) = (actionID, key, takesFrom)
        }
    }

    /// Classic's default key for each action both apps have whose NEXT default differs (classic
    /// `KeyboardShortcutSettings.swift` at v0.65.2.2 against the action catalog, classic ids through the catalog's
    /// legacy aliases), in cmux.json's binding form. Classic's Toggle File Explorer key (Opt-Cmd-B) is already NEXT's
    /// Toggle Right Dock. Left out: keys NEXT
    /// reserves (Cmd-J, the leader), keys NEXT gives another action in one context (Cmd-[ / Cmd-], Cmd-K, Cmd-L,
    /// Cmd-Ctrl-=), Cmd-T (terminal-first already opens a terminal with it), and classic's unbound defaults (NEXT's
    /// extra keys stay).
    public static let keys: [Key] = [
        Key("newCloudWorkspace", "cmd+y"),
        Key("newCloudMachine", "cmd+shift+y", takesFrom: "newCloudWorkspace"),
        Key("showNotifications", "cmd+i", takesFrom: "home.openChiefDock"),
        Key("jumpToLastPrompt", "cmd+shift+b", takesFrom: "bookmark.toggleBar"),
        Key("focusTextBoxInput", "cmd+shift+a", takesFrom: "search.chats"),
        Key("showBrowserJavaScriptConsole", "cmd+opt+c", takesFrom: "inspectBrowserElement"),
        Key("splitBrowserRight", "cmd+opt+d"),
        Key("splitBrowserDown", "cmd+shift+opt+d"),
        Key("openDiffViewer", "cmd+shift+ctrl+d"),
        // Classic's Focus Right Sidebar is NEXT's Focus Dock (its right sidebar is the right dock).
        Key("window.focusDock", "cmd+shift+e"),
    ]
}

extension SettingsController {
    /// ``applyClassicUpgradeDefaults(marker:)`` at launch: a failure is logged and the next launch tries again.
    public func applyClassicUpgradeDefaults(marker: UserDefaults, log: Logger) async {
        do { try await applyClassicUpgradeDefaults(marker: marker, otherChannels: Self.otherClassicChannels()) } catch {
            log.error("classic upgrade defaults not written: \(String(describing: error), privacy: .public)")
        }
    }

    /// Writes ``ClassicUpgradeDefaults``, each part once (its marker records it), only where `cmux.json` holds no
    /// value yet: `tabs.newTabTemplate: terminal` at once, and classic's default keys once the classic shortcut import
    /// ran (`classicShortcutsImported`), so a key the person recorded in classic wins. A key goes in only while no
    /// action in the file holds it, with its `takesFrom` unbind only while that action is unset too. A file another channel
    /// already brought classic into (``ClassicImportRecord``) gets none: an unset key there is the person's choice.
    /// Returns the paths written.
    @discardableResult
    public func applyClassicUpgradeDefaults(marker: UserDefaults, otherChannels: [UserDefaults] = []) async throws -> [[String]] {
        if try await classicImportRecord(marker: marker, otherChannels: otherChannels) != nil, !marker.bool(forKey: ClassicImportRecord.ownerKey) {
            marker.set(true, forKey: ClassicUpgradeDefaults.terminalAppliedKey)
            marker.set(true, forKey: ClassicUpgradeDefaults.appliedKey)
            return []
        }
        var edits: [(path: [String], value: JSONValue)] = []
        let terminalPending = !marker.bool(forKey: ClassicUpgradeDefaults.terminalAppliedKey)
        if terminalPending { edits.append((NewTabTemplate.configPath, .string(NewTabTemplate.terminal.rawValue))) }
        let keysPending = !marker.bool(forKey: ClassicUpgradeDefaults.appliedKey) && marker.bool(forKey: ClassicShortcutImport.importedKey)
        if keysPending {
            let shortcuts = try await file.value(at: ["shortcuts"])?.objectValue ?? [:]
            let bindings = shortcuts["bindings"]?.objectValue ?? [:]
            // Every key the file gives any action, in any form (string, recorder object, chord, alternates, a flat
            // `shortcuts.<id>`): classic's shortcut import writes the recorder's object form.
            let flat = shortcuts.filter { !CmuxConfigSnapshot.reservedShortcutKeys.contains($0.key) }.values
            var held = Set((Array(bindings.values) + flat).compactMap(ShortcutBindingFormat.parse).flatMap(\.keys))
            var rebound: Set<String> = []
            for row in ClassicUpgradeDefaults.keys {
                var ids = [row.actionID]
                if let from = row.takesFrom { ids.append(from) }
                guard let stroke = ShortcutBindingFormat.parseStroke(row.key) else { continue }
                var unset = !held.contains(.stroke(stroke))
                for id in ids where unset {
                    let flatValue = try await file.value(at: ["shortcuts", id])
                    if bindings[id] != nil || flatValue != nil { unset = false }
                }
                // The key's holder is itself a row: it must have moved to its own classic key first.
                let movable = row.takesFrom.map { from in !ClassicUpgradeDefaults.keys.contains { $0.actionID == from } || rebound.contains(from) } ?? true
                guard unset, movable else { continue }
                edits.append((["shortcuts", "bindings", row.actionID], .string(row.key)))
                // An action this pass already moved to its own classic key gives this one up already.
                if let from = row.takesFrom, !rebound.contains(from) { edits.append((["shortcuts", "bindings", from], .null)) }
                held.insert(.stroke(stroke)); rebound.insert(row.actionID)
            }
        }
        let applied = edits.isEmpty ? [] : try await file.setUnset(edits)
        if !applied.isEmpty { await reloadAfterWrite() }
        try await recordClassicImport([:], marker: marker)
        if terminalPending { marker.set(true, forKey: ClassicUpgradeDefaults.terminalAppliedKey) }
        if keysPending { marker.set(true, forKey: ClassicUpgradeDefaults.appliedKey) }
        return applied
    }
}
