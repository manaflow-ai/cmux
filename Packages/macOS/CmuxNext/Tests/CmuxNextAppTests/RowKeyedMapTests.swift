import CmuxNextBridge
import CmuxNextCompat
import CmuxNextTabs
import Testing

/// What a test hears of a `WorkspaceRowChanges`: each report's workspaces (sorted), and how many said "every row".
@MainActor
final class RowChangesHeard {
    let rows: WorkspaceRowChanges
    private(set) var reports: [[String]] = []
    private(set) var alls = 0

    /// `rows` resolves tab `t` to the workspace `ws:t` (a test's resolver; the app's asks its stores).
    init(_ rows: WorkspaceRowChanges = WorkspaceRowChanges()) {
        self.rows = rows
        rows.resolvers.tab = { ["ws:\($0)"] }
        rows.add(self) { [unowned self] change in
            switch change {
            case .workspaces(let ids): self.reports.append(ids.sorted())
            case .all: self.alls += 1
            }
        }
    }

    /// The reports since the last take.
    func take() -> [[String]] {
        defer { reports = [] }
        return reports
    }
}

/// The maps a sidebar row reads name the key of each write themselves (`RowKeyedMap`, `AgentTabRowMap`,
/// `PageInstallCounter`): a write names exactly its key, a key that moves names both keys though the count stays,
/// the same write again names nothing, and a write costs one key however many the map holds.
@MainActor
struct RowKeyedMapTests {
    private static func key(_ id: String, machine: String = "m") -> AgentTabKey { AgentTabKey(machine: machine, key: id) }

    @Test func aTabMapReadForPresenceNamesAnEntryThatCameOrWentOnly() {
        let heard = RowChangesHeard(), map = AgentTabRowMap<Int>(presence: heard.rows)
        map[Self.key("a")] = 1
        #expect(heard.take() == [["ws:a"]])
        map[Self.key("a")] = 2
        #expect(heard.take().isEmpty, "a row reads only whether the tab has an entry: a replaced entry names nothing")
        #expect(map[Self.key("a")] == 2)
        map[Self.key("b")] = nil
        #expect(heard.take().isEmpty, "removing an entry that is not there named a row")
        #expect(map.removeValue(forKey: Self.key("a")) == 2)
        #expect(heard.take() == [["ws:a"]])
        #expect(map.isEmpty)
    }

    @Test func aTabMapReadForItsValuesNamesAValueThatDiffersOnly() {
        let heard = RowChangesHeard(), map = AgentTabRowMap<String>(values: heard.rows)
        map[Self.key("a")] = "one"
        #expect(heard.take() == [["ws:a"]])
        map[Self.key("a")] = "one"
        #expect(heard.take().isEmpty, "the same write again named a row")
        map[Self.key("a")] = "two"
        #expect(heard.take() == [["ws:a"]])
        map[Self.key("a")] = nil
        #expect(heard.take() == [["ws:a"]])
    }

    /// The count compare this replaces named nothing here: one entry went and one came.
    @Test func aTabThatMovesToAnotherKeyNamesBothKeys() {
        let heard = RowChangesHeard(), map = AgentTabRowMap<Int>(presence: heard.rows)
        map[Self.key("provisional")] = 1
        _ = heard.take()
        heard.rows.batch {
            if let value = map.removeValue(forKey: Self.key("provisional")) { map[Self.key("real")] = value }
        }
        #expect(map.count == 1)
        #expect(heard.take() == [["ws:provisional", "ws:real"]])
    }

    @Test func aWriteAmongFifteenThousandEntriesComparesAndNamesOneKey() {
        let heard = RowChangesHeard(), map = AgentTabRowMap<Int>(values: heard.rows), count = 15_000
        for index in 0..<count { map[Self.key("t\(index)")] = index }
        #expect(map.writes == count)
        #expect(heard.rows.published == count, "a write published more than its own key")
        #expect(heard.rows.named == count)
        _ = heard.take()
        map[Self.key("t7000")] = -1
        map[Self.key("t7001")] = 7001
        #expect(map.writes == count + 2, "a write compared more than its own key")
        #expect(heard.take() == [["ws:t7000"]])
        #expect(heard.rows.named == count + 1)
    }

    @Test func aTakenMarkedValueNamesItsTab() {
        let heard = RowChangesHeard(), map = AgentTabRowMap<Int>(presence: heard.rows, marking: { $0 < 0 })
        map[Self.key("page")] = -1
        map[Self.key("chat")] = 1
        _ = heard.take()
        #expect(map.firstMarked(where: { _, _ in true })?.key == Self.key("page"))
        #expect(heard.take().isEmpty, "looking for a marked value named a row")
        #expect(map.firstMarked(take: true, where: { _, _ in true })?.value == -1)
        #expect(heard.take() == [["ws:page"]])
        #expect(map.keys == [Self.key("chat")])
    }

    @Test func removedAliasesAreNamedInOneReport() {
        let heard = RowChangesHeard(), aliases = AgentTabRowMap<String>(values: heard.rows)
        aliases[Self.key("p1")] = "real"
        aliases[Self.key("p2")] = "real"
        aliases[Self.key("other")] = "elsewhere"
        _ = heard.take()
        aliases.removeAliases(of: "real", machine: "m")
        #expect(heard.take() == [["ws:p1", "ws:p2"]])
        #expect(aliases.keys == [Self.key("other")])
        aliases.removeAliases(of: "real", machine: "m")
        #expect(heard.take().isEmpty)
    }

    @Test func aSetOfTabsNamesATabThatCameOrWent() {
        let heard = RowChangesHeard(), linked = AgentTabRowMap<Void>(presence: heard.rows)
        #expect(linked.insert(Self.key("a")))
        #expect(heard.take() == [["ws:a"]])
        #expect(!linked.insert(Self.key("a")))
        #expect(heard.take().isEmpty)
        #expect(linked.contains(Self.key("a")))
        #expect(linked.remove(Self.key("a")) == Self.key("a"))
        #expect(heard.take() == [["ws:a"]])
        #expect(linked.remove(Self.key("a")) == nil)
        #expect(heard.take().isEmpty)
    }

    /// The New Tab pages' second index (`NewTabPageIDs`) follows the same one write, a key at a time.
    @Test func aPresenceMapTellsItsOwnersIndexTheSameKey() {
        let heard = RowChangesHeard(), pages = NewTabPageIDs()
        let map = AgentTabRowMap<Int>(presence: heard.rows, also: { key, now in pages.set(machine: key.machine, key: key.key, shown: now != nil) })
        map[Self.key("a")] = 1
        map[Self.key("b")] = 1
        #expect(pages.ids(machine: "m") == ["a", "b"])
        map[Self.key("a")] = 2
        map[Self.key("a")] = nil
        #expect(pages.ids(machine: "m") == ["b"])
        #expect(!pages.contains("a", machine: "m"))
        #expect(heard.take() == [["ws:a"], ["ws:b"], ["ws:a"]])
    }

    @Test func aKeyedDictionaryNamesTheKeyOfEachWriteThatDiffers() {
        let heard = RowChangesHeard()
        let presence = RowKeyedMap<String, Int>(presence: { key, _ in heard.rows.changed(key) })
        presence["a"] = 1
        presence["a"] = 2
        presence["b"] = nil
        #expect(heard.take() == [["a"]])
        presence["b"] = presence.removeValue(forKey: "a")
        #expect(heard.take() == [["a"], ["b"]], "a key swap at one count names both keys")
        #expect(presence.all == ["b": 2])

        let values = RowKeyedMap<String, Int>(values: { key, _ in heard.rows.changed(key) })
        values["a"] = 1
        values["a"] = 1
        values["a"] = 2
        #expect(heard.take() == [["a"], ["a"]])
        for index in 0..<15_000 { values["k\(index)"] = index }
        let writes = values.writes
        _ = heard.take()
        values["k9"] = 0
        #expect(values.writes == writes + 1, "a write compared more than its own key")
        #expect(heard.take() == [["k9"]])
    }

    @Test func aPageInstallBumpNamesItsTabsInOneReport() {
        let heard = RowChangesHeard(), installs = PageInstallCounter(rows: heard.rows)
        installs.bump(["a"])
        #expect(heard.take() == [["ws:a"]])
        #expect(installs.generation(of: "a") == 1)
        installs.bump(["a", "b"], installed: false)
        #expect(heard.take() == [["ws:a", "ws:b"]])
        installs.bump([String]())
        #expect(heard.take().isEmpty)
        installs.forget("never-installed")
        #expect(heard.take().isEmpty, "forgetting a tab that had no page named a row")
        installs.forget("a")
        #expect(heard.take() == [["ws:a"]])
        #expect(installs.generation(of: "a") == 0)
        installs.forget("a")
        #expect(heard.take().isEmpty)
    }
}
