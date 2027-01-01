import CmuxNextDaemon
import Foundation
import Testing

/// The daemon's side of a window record, as `state/window_record_patch.rs` keeps it: a patch's removes
/// apply first, an insert puts its key before the entry it names (last with none), and a patch at
/// another revision than the record's is `revision.conflict`.
final class FakeWindowRecords: WindowRecordWriting, @unchecked Sendable {
    var records: [String: (image: WindowRecordImage, revision: Int)] = [:]
    var patches: [JSONValue] = []
    var wholePuts = 0
    var reads = 0
    /// Refuse each write with this, as the daemon refuses a record over its limit.
    var refusal: DaemonError?
    /// The stored records are placeholders of an older build: no install lists them as its own.
    var placeholders = false

    func windowRecordIDs(installID: String) async throws -> [String] { placeholders ? [] : Array(records.keys) }

    func windowRecordImage(installID: String, windowID: String) async throws -> (image: WindowRecordImage, revision: String)? {
        reads += 1
        return records[windowID].map { ($0.image, String($0.revision)) }
    }

    func putWindowRecord(installID: String, windowID: String, record: JSONValue) async throws {
        if let refusal { throw refusal }
        wholePuts += 1
        var image = WindowRecordImage()
        if case .object(let fields) = record {
            image.head = fields.filter { $0.key != "workspace_keys" && $0.key != "selected_tabs" }
            image.workspaceKeys = (fields["workspace_keys"]?.arrayValue ?? []).compactMap(\.stringValue)
            if case .object(let tabs)? = fields["selected_tabs"] { image.selectedTabs = tabs.compactMapValues(\.stringValue) }
        }
        records[windowID] = (image, (records[windowID]?.revision ?? 0) + 1)
    }

    func patchWindowRecord(installID: String, windowID: String, patch: JSONValue, expectedRevision: String?) async throws -> String {
        if let refusal { throw refusal }
        let current = records[windowID]
        if let expectedRevision, expectedRevision != String(current?.revision ?? 0) {
            throw DaemonError.command(cmd: "window_record.put", message: "conflict", code: "revision.conflict")
        }
        patches.append(patch)
        var image = current?.image ?? WindowRecordImage()
        if case .object(let set)? = patch["set"] { for (field, value) in set { image.head[field] = value } }
        for field in patch["unset"]?.arrayValue ?? [] { image.head[field.stringValue ?? ""] = nil }
        for pane in patch["selected_tabs"]?["remove"]?.arrayValue ?? [] { image.selectedTabs[pane.stringValue ?? ""] = nil }
        if case .object(let tabs)? = patch["selected_tabs"]?["set"] { for (pane, tab) in tabs { image.selectedTabs[pane] = tab.stringValue } }
        let removed = Set((patch["workspace_keys"]?["remove"]?.arrayValue ?? []).compactMap(\.stringValue))
        image.workspaceKeys.removeAll { removed.contains($0) }
        for insert in patch["workspace_keys"]?["insert"]?.arrayValue ?? [] {
            guard let key = insert["key"]?.stringValue else { continue }
            image.workspaceKeys.removeAll { $0 == key }
            if let before = insert["before"]?.stringValue {
                guard let at = image.workspaceKeys.firstIndex(of: before) else {
                    throw DaemonError.command(cmd: "window_record.put", message: "no entry \(before)", code: "validation.invalid")
                }
                image.workspaceKeys.insert(key, at: at)
            } else {
                image.workspaceKeys.append(key)
            }
        }
        let revision = (current?.revision ?? 0) + 1
        records[windowID] = (image, revision)
        return String(revision)
    }

    func deleteWindowRecord(installID: String, windowID: String) async throws { records[windowID] = nil }
}

/// A window's record is written as what changed (`WindowRecordPatch`, `WindowRecordMirror`). The whole
/// record of a window of about 1,475 workspaces passed the daemon's 64 KiB limit: each put was refused,
/// the refusal was only logged, and the save reported success.
@Suite
struct WindowRecordPatchTests {
    static func window(_ keys: [String], tabs: [String: String] = [:], focus: String? = nil, order: Int = 0) -> WindowRecord {
        var record = WindowRecord(id: "w1", workspaceKey: keys.first.map { WorkspaceKey(rawValue: $0) },
                                  workspaceKeys: keys.map { WorkspaceKey(rawValue: $0) })
        record.selectedTabs = tabs
        record.focusedPane = focus
        record.order = order
        return record
    }

    static func keys(_ range: Range<Int>) -> [String] { range.map { "key-\($0)" } }

    static func operations(_ patch: JSONValue) -> Int {
        (patch["workspace_keys"]?["remove"]?.arrayValue?.count ?? 0) + (patch["workspace_keys"]?["insert"]?.arrayValue?.count ?? 0)
            + (patch["selected_tabs"]?["remove"]?.arrayValue?.count ?? 0)
            + ({ if case .object(let tabs)? = patch["selected_tabs"]?["set"] { return tabs.count }; return 0 }())
    }

    @Test func aChangeOfOneTabIsOnePatchOfThatTabAtAnySize() async throws {
        for size in [96, 1_500, 15_000] {
            let store = FakeWindowRecords()
            let mirror = WindowRecordMirror()
            let keys = Self.keys(0..<size)
            #expect(await mirror.sync([Self.window(keys, tabs: ["pane-1": "tab-1"])], installID: "i", client: store,
                                      patches: true, log: { _ in }) == nil)
            #expect(store.records["w1"]?.image.workspaceKeys == keys)
            // The first write is sent in chunks the daemon takes.
            #expect(store.patches.allSatisfy { Self.operations($0) <= WindowRecordPatch.maxOperations })
            store.patches = []
            #expect(await mirror.sync([Self.window(keys, tabs: ["pane-1": "tab-2"], focus: "pane-1")], installID: "i",
                                      client: store, patches: true, log: { _ in }) == nil)
            #expect(store.patches == [.object(["set": .object(["focused_pane": .string("pane-1")]),
                                               "selected_tabs": .object(["set": .object(["pane-1": .string("tab-2")])])])],
                    "one patch of one tab and the focus at \(size) workspaces")
            // One more workspace, first in the list: one insert.
            store.patches = []
            await mirror.sync([Self.window(["new"] + keys, tabs: ["pane-1": "tab-2"], focus: "pane-1")], installID: "i",
                              client: store, patches: true, log: { _ in })
            #expect(store.patches.count == 1 && Self.operations(store.patches[0]) == 1)
            #expect(store.records["w1"]?.image.workspaceKeys == ["new"] + keys)
            // An unchanged window writes nothing.
            store.patches = []
            await mirror.sync([Self.window(["new"] + keys, tabs: ["pane-1": "tab-2"], focus: "pane-1")], installID: "i",
                              client: store, patches: true, log: { _ in })
            #expect(store.patches.isEmpty)
        }
    }

    @Test func thePatchesTakeAnyListToAnyOther() async throws {
        var generator = SystemRandomNumberGenerator()
        for round in 0..<200 {
            let store = FakeWindowRecords()
            let mirror = WindowRecordMirror()
            var keys = Self.keys(0..<Int.random(in: 0...40, using: &generator))
            for step in 0..<6 {
                await mirror.sync([Self.window(keys, order: step)], installID: "i", client: store, patches: true, log: { _ in })
                #expect(store.records["w1"]?.image.workspaceKeys == keys, "round \(round) step \(step)")
                // Remove some, move some, add some.
                keys.removeAll { _ in Int.random(in: 0..<5, using: &generator) == 0 }
                keys.shuffle(using: &generator)
                if Bool.random(using: &generator) { keys.sort() }
                for added in 0..<Int.random(in: 0...4, using: &generator) {
                    keys.insert("new-\(round)-\(step)-\(added)", at: Int.random(in: 0...keys.count, using: &generator))
                }
            }
        }
    }

    @Test func aMoveOfOneWorkspaceIsOneInsert() {
        let old = WindowRecordImage(workspaceKeys: Self.keys(0..<1_000))
        var moved = old
        moved.workspaceKeys.insert(moved.workspaceKeys.remove(at: 700), at: 3)
        let patches = WindowRecordPatch.patches(from: old, to: moved)
        #expect(patches == [.object(["workspace_keys": .object(["insert": .array([
            .object(["key": .string("key-700"), "before": .string("key-3")]),
        ])])])])
        #expect(WindowRecordPatch.patches(from: old, to: old).isEmpty)
    }

    @Test func aRefusedWriteIsReturnedOnceAndSentAgainWhenTheRecordChanges() async throws {
        for patches in [true, false] {
            let store = FakeWindowRecords()
            let mirror = WindowRecordMirror()
            var logged: [String] = []
            store.refusal = .command(cmd: "window_record.put", message: "record exceeds 65536 bytes", code: "validation.invalid")
            let failure = await mirror.sync([Self.window(Self.keys(0..<3))], installID: "i", client: store, patches: patches) {
                logged.append($0)
            }
            guard case .command(_, let message, _, _, _)? = failure as? DaemonError else {
                Issue.record("the refusal was not returned: \(String(describing: failure))"); return
            }
            #expect(message == "record exceeds 65536 bytes")
            // The same record is not sent again: nothing more is refused, returned or logged.
            store.refusal = nil
            #expect(await mirror.sync([Self.window(Self.keys(0..<3))], installID: "i", client: store, patches: patches) {
                logged.append($0)
            } == nil)
            #expect(logged.count == 1 && store.records.isEmpty)
            // A record that differs is sent, and stored.
            #expect(await mirror.sync([Self.window(Self.keys(0..<4))], installID: "i", client: store, patches: patches,
                                      log: { _ in }) == nil)
            #expect(store.records["w1"]?.image.workspaceKeys == Self.keys(0..<4))
        }
    }

    @Test func aWriteThatFailedOnTheWayIsReturnedAndTriedAgain() async throws {
        let store = FakeWindowRecords()
        let mirror = WindowRecordMirror()
        store.refusal = .timedOut("window_record.put")
        #expect(await mirror.sync([Self.window(Self.keys(0..<3))], installID: "i", client: store, patches: true,
                                  log: { _ in }) != nil)
        store.refusal = nil
        #expect(await mirror.sync([Self.window(Self.keys(0..<3))], installID: "i", client: store, patches: true,
                                  log: { _ in }) == nil)
        #expect(store.records["w1"]?.image.workspaceKeys == Self.keys(0..<3))
    }

    @Test func aPatchAtAStaleRevisionReadsTheRecordAndWritesTheDifference() async throws {
        let store = FakeWindowRecords()
        let mirror = WindowRecordMirror()
        await mirror.sync([Self.window(Self.keys(0..<2_000))], installID: "i", client: store, patches: true, log: { _ in })
        // Another writer changed the record: the mirror's revision is stale, and so is its image.
        store.records["w1"]?.image.workspaceKeys.removeFirst(500)
        store.records["w1"]?.revision += 1
        store.patches = []
        store.reads = 0
        let wanted = Self.keys(0..<2_000) + ["last"]
        #expect(await mirror.sync([Self.window(wanted)], installID: "i", client: store, patches: true, log: { _ in }) == nil)
        #expect(store.reads == 1)
        #expect(store.records["w1"]?.image.workspaceKeys == wanted)
        // What it lost comes back in chunks, none over the daemon's limit.
        #expect(store.patches.count >= 3)
        #expect(store.patches.allSatisfy { Self.operations($0) <= WindowRecordPatch.maxOperations })
    }

    @Test func theFirstPatchOfAWindowAnOlderBuildLeftStartsFromItsPlaceholder() async throws {
        let store = FakeWindowRecords()
        store.placeholders = true
        store.records["w1"] = (WindowRecordImage(head: ["id": .string("w1"), "frame": .object(["x": .number(1)]),
                                                        "focused_panes": .object(["key-0": .string("pane-9")])],
                                                 workspaceKeys: ["gone", "key-0", "key-1"], selectedTabs: ["pane-9": "tab-9"]), 1)
        let mirror = WindowRecordMirror()
        #expect(await mirror.sync([Self.window(Self.keys(0..<3), tabs: ["pane-1": "tab-1"])], installID: "i", client: store,
                                  patches: true, log: { _ in }) == nil)
        // One patch at the placeholder's revision: what the window lacks is removed, the rest stays.
        #expect(store.patches.count == 1 && store.records["w1"]?.revision == 2)
        #expect(store.records["w1"]?.image.workspaceKeys == Self.keys(0..<3))
        #expect(store.records["w1"]?.image.selectedTabs == ["pane-1": "tab-1"])
        #expect(store.records["w1"]?.image.head["frame"] == nil && store.records["w1"]?.image.head["focused_panes"] == nil)
    }

    @Test func theFieldsOfALongWriteGoWithItsLastPatchAndATwiceListedKeyCountsOnce() {
        var closed = WindowRecordImage(head: ["open": .bool(false)], workspaceKeys: Self.keys(0..<600) + ["key-5"])
        let patches = WindowRecordPatch.patches(from: nil, to: closed)
        #expect(patches.count == 3)
        #expect(patches.dropLast().allSatisfy { $0["set"] == nil } && patches.last?["set"] != nil)
        #expect(patches.map(Self.operations).reduce(0, +) == 600)
        closed.workspaceKeys = Self.keys(0..<600)
        #expect(WindowRecordPatch.patches(from: closed, to: closed).isEmpty)
    }

    @Test func aDaemonWithoutPatchesGetsTheRecordWhole() async throws {
        let store = FakeWindowRecords()
        let mirror = WindowRecordMirror()
        await mirror.sync([Self.window(Self.keys(0..<5), tabs: ["pane-1": "tab-1"])], installID: "i", client: store,
                          patches: false, log: { _ in })
        #expect(store.wholePuts == 1 && store.patches.isEmpty)
        #expect(store.records["w1"]?.image.workspaceKeys == Self.keys(0..<5))
        #expect(store.records["w1"]?.image.selectedTabs == ["pane-1": "tab-1"])
    }

    @Test func docksMirrorIntoWindowRecordHeadAndUnsetWhenUndocked() async throws {
        let store = FakeWindowRecords()
        let mirror = WindowRecordMirror()
        var docked = Self.window(["stage-1", "dock-1"])
        docked.docks = [WindowDockRecord(edge: "right", workspaceKey: WorkspaceKey(rawValue: "dock-1"),
                                         mode: "docked", extentPermille: 300, hidden: false)]
        #expect(await mirror.sync([docked], installID: "i", client: store, patches: true, log: { _ in }) == nil)
        let expected: JSONValue = .array([.object(["edge": .string("right"), "workspace_key": .string("dock-1")])])
        #expect(store.records["w1"]?.image.head["docks"] == expected)

        // Resize and hide/show do not churn window_records; the workspace stays docked.
        store.patches = []
        docked.docks = [WindowDockRecord(edge: "right", workspaceKey: WorkspaceKey(rawValue: "dock-1"),
                                         mode: "floating", extentPermille: 450, hidden: true)]
        #expect(await mirror.sync([docked], installID: "i", client: store, patches: true, log: { _ in }) == nil)
        #expect(store.patches.isEmpty)

        // Undocking removes `docks` from the daemon head so a later last-tab close closes the workspace again.
        store.patches = []
        docked.docks = nil
        #expect(await mirror.sync([docked], installID: "i", client: store, patches: true, log: { _ in }) == nil)
        #expect(store.records["w1"]?.image.head["docks"] == nil)
        #expect(store.patches == [.object(["unset": .array([.string("docks")])])])
    }

    /// The right Dock's panel flag reaches the daemon (`sidebar_panel`, `workspace-kind-dock-v1`): the daemon marks that
    /// workspace kind `dock`, so the phone, the CLI and Cloud list no Dock as a workspace (cmux iOS listed a "Dock" row).
    /// A workspace docked by hand writes no flag, and the flag is set once, so hide/show still writes nothing.
    @Test func theDockPanelFlagMirrorsIntoTheHead() async throws {
        let store = FakeWindowRecords()
        let mirror = WindowRecordMirror()
        var docked = Self.window(["stage-1", "dock-1", "left-1"])
        docked.docks = [WindowDockRecord(edge: "right", workspaceKey: WorkspaceKey(rawValue: "dock-1"),
                                         mode: "docked", extentPermille: 300, hidden: true, isSidebarPanel: true),
                        WindowDockRecord(edge: "left", workspaceKey: WorkspaceKey(rawValue: "left-1"),
                                         mode: "docked", extentPermille: 300, hidden: false)]
        #expect(await mirror.sync([docked], installID: "i", client: store, patches: true, log: { _ in }) == nil)
        let expected: JSONValue = .array([
            .object(["edge": .string("right"), "workspace_key": .string("dock-1"), "sidebar_panel": .bool(true)]),
            .object(["edge": .string("left"), "workspace_key": .string("left-1")]),
        ])
        #expect(store.records["w1"]?.image.head["docks"] == expected)

        store.patches = []
        docked.docks?[0].hidden = false
        #expect(await mirror.sync([docked], installID: "i", client: store, patches: true, log: { _ in }) == nil)
        #expect(store.patches.isEmpty)
    }
}
