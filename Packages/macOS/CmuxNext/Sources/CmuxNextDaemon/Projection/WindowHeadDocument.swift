import Foundation

/// The saved windows without their lists (the `windows-head` projection): each window's small
/// fields, and what `WindowStateDocument` keeps beside the windows. A window's lists (the
/// workspaces it lists, the selected tab of each pane, the pane last focused in each workspace,
/// the machine of each workspace on another machine) are in its window record, written by patches
/// of what changed (`WindowRecordMirror`, `window-record-patch-v2`).
///
/// The whole document (`windows`) held the lists too and was written whole on every change: 53
/// bytes a workspace measured on one Mac (2026-12-07), about 800 KB for a window of 15,000
/// workspaces, and refused past 1 MiB (about 19,700). This document's size does not grow with what
/// a window lists (it grows with the windows, a few hundred bytes each), so a change writes what
/// changed.
///
/// The whole document stays: a daemon or a build without `window-record-patch-v2` writes it on
/// every save, and this build writes it at quit while it fits its limit. `wholeRevision` is the
/// whole document's revision when this one was written: at launch the two are equal while the
/// whole document was not written since with other windows, and then this document with the
/// records' lists is the newer state (`WindowStateStore.load`). A whole document written since
/// (the quit's, an older build's) has another revision and wins: it is the newest, and it holds
/// everything. One written since with the body it had keeps its revision (the daemon writes
/// nothing for it): the save that wrote it then writes this document too
/// (`WindowStateStore.save`).
public struct WindowHeadDocument: Codable, Sendable, Hashable {
    public static let schemaVersion: UInt32 = 1

    /// The subject of the head document beside the whole document at `whole`.
    public static func subject(of whole: String) -> String { whole + "-head" }

    /// The saved windows, every list of every window empty.
    public var document: WindowStateDocument
    /// The whole document's projection revision when this one was written.
    public var wholeRevision: UInt64
    /// The install whose window records hold the windows' lists.
    public var listsInstall: String

    enum CodingKeys: String, CodingKey {
        case document
        case wholeRevision = "whole_revision"
        case listsInstall = "lists_install"
    }

    /// The head of `document`.
    public init(document: WindowStateDocument, wholeRevision: UInt64, listsInstall: String) {
        var head = document
        head.windows = document.windows.map { window in
            var window = window
            window.workspaceKeys = []
            window.selectedTabs = [:]
            window.focusedPanes = [:]
            window.workspaceMachines = [:]
            return window
        }
        // Read once by an import that empties it; the whole document keeps it until then.
        head.legacyAgentTabs = [:]
        self.document = head
        self.wholeRevision = wholeRevision
        self.listsInstall = listsInstall
    }

    /// The saved windows with what each window's record holds (`lists`, by window id: its lists,
    /// and the small fields a record keeps, `WindowRecordMirror.window(_:holding:)`), and from
    /// `whole` what only the whole document keeps. A save writes the records before this document,
    /// so a record is as new as this document or newer (a save that stopped before its head
    /// document). Nil when a window has no record, or one that a build which does
    /// not keep every list in it wrote last (`WindowRecordImage.holdsEveryList`): its lists are not
    /// all stored, and the whole document is the saved state.
    ///
    /// A record is not always written at once: a change of several patches states the small fields
    /// with its last one (`WindowRecordPatch.patches`), so a save that stopped between two of them
    /// left the workspace the window showed before, which an earlier patch may have taken off its
    /// list. A shown workspace that no window lists is that one, and the window shows the first it
    /// lists instead. One that another window lists stays: a window shows the workspaces of a
    /// space it shares without listing them (the app's `WindowRegistry.record`).
    public func restored(lists: [String: WindowRecordImage], whole: WindowStateDocument) -> WindowStateDocument? {
        var restored = document
        restored.legacyAgentTabs = whole.legacyAgentTabs
        var windows: [WindowRecord] = []
        for window in document.windows {
            guard let image = lists[window.id], image.holdsEveryList else { return nil }
            windows.append(WindowRecordMirror.window(window, holding: image))
        }
        let listed = Set(windows.flatMap(\.workspaceKeys))
        restored.windows = windows.map { window in
            guard let shown = window.workspaceKey, !listed.contains(shown), let first = window.workspaceKeys.first else { return window }
            var window = window
            window.workspaceKey = first
            return window
        }
        return restored
    }

    /// The saved windows for a frame drawn before the daemon answers (`LaunchSnapshot`, which holds
    /// the two documents and no window record): this document's windows, each with the lists
    /// `whole` holds of it. Those are the lists of the last whole write, and a window opened since
    /// lists nothing here; the launch's read of the daemon replaces them (`WindowStateStore.load`).
    public func provisional(over whole: WindowStateDocument) -> WindowStateDocument {
        let listed = Dictionary(whole.windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var provisional = document
        provisional.legacyAgentTabs = whole.legacyAgentTabs
        provisional.windows = document.windows.map { window in
            guard let lists = listed[window.id] else { return window }
            var window = window
            window.workspaceKeys = lists.workspaceKeys
            window.selectedTabs = lists.selectedTabs
            window.focusedPanes = lists.focusedPanes
            window.workspaceMachines = lists.workspaceMachines
            return window
        }
        return provisional
    }

    func jsonValue() throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(self))
    }

    init(jsonValue: JSONValue) throws {
        self = try JSONDecoder().decode(WindowHeadDocument.self, from: JSONEncoder().encode(jsonValue))
    }
}

/// What a save's write of the windows' lists came to (`WindowStateStore.save`).
public struct WindowListsWrite: Sendable {
    /// The first write the daemon refused: the save's actions fail with it.
    public var failure: (any Error)?
    /// The install whose window records now hold every list of every window; nil when they do not
    /// (a daemon without `window-record-patch-v2`, no install identity, a write that failed).
    public var install: String?

    public init(failure: (any Error)? = nil, install: String? = nil) {
        self.failure = failure
        self.install = install
    }
}

/// One stored projection: its revision (0: none), schema and value (`.null`: none).
public struct StoredWindowProjection: Sendable {
    public var revision: UInt64
    public var schemaVersion: UInt32
    public var value: JSONValue

    public init(revision: UInt64, schemaVersion: UInt32, value: JSONValue) {
        self.revision = revision
        self.schemaVersion = schemaVersion
        self.value = value
    }
}

/// Where the window documents are stored: the daemon's `personal` frontend projections
/// (`DaemonConnection`), or a test's store.
public protocol WindowProjectionStorage: Sendable {
    /// The projection at `subject`. `timeout` replaces the control-plane deadline.
    func windowProjection(subject: String, timeout: Duration?) async throws -> StoredWindowProjection
    /// Writes the projection at `expectedRevision` and answers its new revision; another revision
    /// stored throws a command error whose message holds "revision conflict".
    func putWindowProjection(subject: String, schemaVersion: UInt32, value: JSONValue,
                             expectedRevision: UInt64) async throws -> UInt64
}

extension DaemonConnection: WindowProjectionStorage {
    public func windowProjection(subject: String, timeout: Duration?) async throws -> StoredWindowProjection {
        let stored = if let timeout {
            try await frontendProjection(subject: subject, timeout: timeout)
        } else {
            try await frontendProjection(subject: subject)
        }
        return StoredWindowProjection(revision: stored.projectionRevision, schemaVersion: stored.schemaVersion,
                                      value: stored.projection)
    }

    public func putWindowProjection(subject: String, schemaVersion: UInt32, value: JSONValue,
                                    expectedRevision: UInt64) async throws -> UInt64 {
        try await putFrontendProjection(subject: subject, schemaVersion: schemaVersion, projection: value,
                                        expectedRevision: expectedRevision).projectionRevision
    }
}
