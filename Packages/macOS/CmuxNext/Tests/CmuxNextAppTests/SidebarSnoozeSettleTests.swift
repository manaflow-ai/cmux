import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Behavioral coverage for chat snooze + settle/complete across decoding, ranking, folds,
/// optimistic RPC sync, rollback, Undo toasts, and focused-row keyboard triage.
@MainActor
struct SidebarSnoozeSettleTests {
    static let socket = "/tmp/pv-snooze-settle-acpmux.sock"

    private static func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        cal.locale = Locale(identifier: "en_US_POSIX")
        return cal
    }

    private static func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        let cal = Self.utcCalendar()
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    @Test func snoozePresetsResolveAndHideTonightAfterSixPM() {
        let cal = Self.utcCalendar()
        // Wednesday Dec 9, 2026 10:00 UTC
        let morning = Self.date(2026, 12, 9, 10, 0)
        #expect(SnoozeChoice.menuChoices(now: morning, calendar: cal) == [.oneHour, .tonight, .tomorrow, .nextWeek, .untilNeeded])
        #expect(SnoozeChoice.oneHour.resolve(now: morning, calendar: cal) == .until(Self.date(2026, 12, 9, 11, 0)))
        #expect(SnoozeChoice.tonight.resolve(now: morning, calendar: cal) == .until(Self.date(2026, 12, 9, 18, 0)))
        #expect(SnoozeChoice.tomorrow.resolve(now: morning, calendar: cal) == .until(Self.date(2026, 12, 10, 9, 0)))
        #expect(SnoozeChoice.nextWeek.resolve(now: morning, calendar: cal) == .until(Self.date(2026, 12, 14, 9, 0)))
        #expect(SnoozeChoice.untilNeeded.resolve(now: morning, calendar: cal) == .untilNeeded)

        // Past 18:00: Tonight is hidden in the menu and rolls to tomorrow 18:00 if invoked directly.
        let evening = Self.date(2026, 12, 9, 19, 15)
        #expect(SnoozeChoice.menuChoices(now: evening, calendar: cal) == [.oneHour, .tomorrow, .nextWeek, .untilNeeded])
        #expect(SnoozeChoice.tonight.resolve(now: evening, calendar: cal) == .until(Self.date(2026, 12, 10, 18, 0)))

        // On Monday, Next Week advances to the following Monday (+7 days).
        let monday = Self.date(2026, 12, 7, 8, 0)
        #expect(SnoozeChoice.nextWeek.resolve(now: monday, calendar: cal) == .until(Self.date(2026, 12, 14, 9, 0)))

        // Compact wake labels.
        #expect(SnoozeChoice.compactWakeLabel(until: nil, untilNeeded: true, now: morning, calendar: cal) == "Until needed")
        #expect(SnoozeChoice.compactWakeLabel(until: morning.addingTimeInterval(45 * 60), untilNeeded: false, now: morning, calendar: cal) == "45m")
    }

    @Test func laneAndDetailDecodeSnoozeSettleAndNeverSettleTags() throws {
        let futureMs = UInt64((Date().timeIntervalSince1970 + 3600) * 1000)
        let snoozedLane = try #require(AgentActivityLane.of(summary: [
            "sessionId": "s-snoozed",
            "name": "s-snoozed",
            "lane": ["state": "idle", "since": futureMs - 60_000],
            "tags": ["snoozedUntil": String(futureMs), "snoozedAt": String(futureMs - 60_000), "autoSettle": "never"],
        ]))
        #expect(snoozedLane.isSnoozed(at: Date()))
        #expect(!snoozedLane.snoozedUntilNeeded)
        #expect(snoozedLane.neverSettle)

        let neededLane = try #require(AgentActivityLane.of(summary: [
            "sessionId": "s-needed",
            "name": "s-needed",
            "lane": ["state": "working", "since": futureMs - 60_000],
            "tags": ["snoozedUntil": "needed", "snoozeWokeAt": String(futureMs - 10_000)],
        ]))
        #expect(neededLane.snoozedUntilNeeded)
        #expect(neededLane.isSnoozed(at: Date()))
        #expect(neededLane.snoozeWokeAt != nil)

        let detail = try #require(AgentChatDetail.of(summary: [
            "cwd": "/src/cmux",
            "tags": ["archived": String(futureMs), "settled": "merged", "autoSettle": "never"],
        ]))
        #expect(detail.archived)
        #expect(detail.settledReason == "merged")
        #expect(detail.neverSettle)
    }

    @Test func snoozeWakeSettleReopenAndNeverSettleSyncWithDaemonAndFolds() async throws {
        let store = AgentLaneStore()
        store.socketPath = Self.socket
        store.live = true
        let turns = AgentTurnStateStore()
        let now = Date()
        store.lanes["alpha"] = AgentActivityLane(
            id: "alpha", name: "alpha", title: "Fix auth", peer: nil, parent: nil,
            state: .idle, since: now.addingTimeInterval(-120), error: nil, unread: true, project: "cmux"
        )
        store.lanes["beta"] = AgentActivityLane(
            id: "beta", name: "beta", title: "Ship snooze", peer: nil, parent: nil,
            state: .idle, since: now.addingTimeInterval(-60), error: nil, unread: true, project: "cmux",
            snoozeWokeAt: now.addingTimeInterval(-5)
        )

        let (events, sink) = AsyncStream.makeStream(of: String.self)
        let chats = AgentPriorityChats(
            marks: AgentPriorityMarks(defaults: nil),
            stores: [store],
            checksFailing: { _ in false },
            archivedChats: turns.archivedChats,
            archive: { _, id in sink.yield("archive:\(id)") },
            unarchive: { _, id in sink.yield("unarchive:\(id)") },
            snooze: { _, id, target in
                let kind = target == nil ? "wake" : (target?.isUntilNeeded == true ? "needed" : "timed")
                sink.yield("snooze:\(id):\(kind)")
            },
            settle: { _, id, settled in sink.yield("settle:\(id):\(settled)") },
            autoSettle: { _, id, never in sink.yield("autoSettle:\(id):\(never)") }
        )
        let feed = SidebarPriorityFeed(
            settings: .init(enabled: { true }, shown: { true }),
            hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { action in
                ChatTriageActions.performTriage(action, chats: chats, toasts: CmuxToastCenter())
            }, toggleShown: {}),
            chats: chats
        )

        // Woke unread row shows wokeFromSnooze == true.
        let initial = try #require(feed.panel())
        #expect(initial.entries.first(where: { $0.id == "beta" })?.wokeFromSnooze == true)
        #expect(!initial.snoozed.isVisible)
        #expect(!initial.done.isVisible)

        // Snooze alpha until needed -> leaves active entries, appears in Snoozed fold (folded by default).
        feed.perform(.snoozeChoice("alpha", .untilNeeded))
        let afterSnooze = try #require(feed.panel())
        #expect(afterSnooze.entries.map(\.id) == ["beta"])
        #expect(afterSnooze.snoozed.count == 1)
        #expect(afterSnooze.snoozed.folded)
        feed.perform(.setSnoozedFolded(false))
        let openSnooze = try #require(feed.panel())
        #expect(openSnooze.snoozed.rows.map(\.id) == ["alpha"])
        #expect(openSnooze.snoozed.rows.first?.untilNeeded == true)

        var iter = events.makeAsyncIterator()
        #expect(await iter.next() == "snooze:alpha:needed")

        // Wake alpha -> returns to active entries and sends wake RPC.
        feed.perform(.wake("alpha"))
        #expect(try #require(feed.panel()).entries.map(\.id).contains("alpha"))
        #expect(await iter.next() == "snooze:alpha:wake")

        // Settle beta -> leaves active entries, appears in Done fold (NOT plain Archived fold!).
        feed.perform(.settle("beta"))
        let afterSettle = try #require(feed.panel())
        #expect(!afterSettle.entries.map(\.id).contains("beta"))
        #expect(afterSettle.done.count == 1)
        #expect(afterSettle.archived.count == 0, "settled chat goes to Done fold, not plain Archived")
        feed.perform(.setDoneFolded(false))
        #expect(try #require(feed.panel()).done.rows.map(\.id) == ["beta"])
        #expect(await iter.next() == "settle:beta:true")

        // Reopen beta -> returns to active list.
        feed.perform(.reopen("beta"))
        #expect(try #require(feed.panel()).entries.map(\.id).contains("beta"))
        #expect(await iter.next() == "settle:beta:false")

        // Never Auto-Settle toggles on and off.
        feed.perform(.toggleNeverSettle("alpha"))
        #expect(chats.isNeverSettle("alpha"))
        #expect(await iter.next() == "autoSettle:alpha:true")
        feed.perform(.toggleNeverSettle("alpha"))
        #expect(!chats.isNeverSettle("alpha"))
        #expect(await iter.next() == "autoSettle:alpha:false")
    }

    @Test func focusedRowKeyboardShortcutSettlesChat() throws {
        let entry = SidebarPriorityEntry(id: "chat-1", title: "Review PR", state: .done, unread: true)
        let row = SidebarPriorityRowView(entry: entry)
        var received: [SidebarPriorityAction] = []
        row.onAction = { received.append($0) }
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
            windowNumber: 0, context: nil, characters: "s", charactersIgnoringModifiers: "s",
            isARepeat: false, keyCode: 1
        ))
        row.keyDown(with: event)
        #expect(received == [.settle("chat-1")])
    }

    @Test func priorityRowPlacesPinOnLeftAndFreesTrailingActions() throws {
        var received: [SidebarPriorityAction] = []
        let unpinned = SidebarPriorityEntry(id: "chat-pin", title: "Review auth PR", project: "api", preview: "Ready", state: .done, unread: true)
        let row = SidebarPriorityRowView(entry: unpinned)
        row.frame = NSRect(x: 0, y: 0, width: 280, height: SidebarPriorityRowView.height(unpinned))
        row.onAction = { received.append($0) }
        row.layoutSubtreeIfNeeded()

        // Unpinned at rest: brand icon shows on the left, pin is hidden.
        #expect(!row.agentIcon.isHidden)
        #expect(row.pin.isHidden)

        // Unpinned on hover: pin takes the left icon column, freeing the right for mark-read/snooze/settle/archive.
        row.isHovered = true
        row.layoutSubtreeIfNeeded()
        #expect(row.agentIcon.isHidden)
        #expect(!row.pin.isHidden)
        #expect(row.pin.frame.midX < row.bounds.midX, "priority pin should sit on the left")
        #expect(row.trailingButtons.allSatisfy { !$0.isHidden && $0.frame.midX > row.bounds.midX })
        #expect(!row.trailingButtons.contains { $0 === row.pin })
        #expect(row.pin.accessibilityPerformPress())
        #expect(received == [.togglePin("chat-pin")])

        // Pinned at rest: filled pin stays visible on the left; hover flips it to Unpin.
        var pinnedEntry = unpinned
        pinnedEntry.pinned = true
        row.isHovered = false
        row.configure(pinnedEntry)
        row.layoutSubtreeIfNeeded()
        #expect(row.agentIcon.isHidden)
        #expect(!row.pin.isHidden)
        #expect(row.pin.icon == .statePinned)
        #expect(row.pin.label == CmuxNextSidebar.Strings.priorityUnpin)

        row.isHovered = true
        row.layoutSubtreeIfNeeded()
        #expect(!row.pin.isHidden)
        #expect(row.pin.icon == .browserToolbarUnpin)
        #expect(row.pin.frame.midX < row.bounds.midX)
    }

    @Test func priorityMenuRowsUseRegisteredActionPayloads() throws {
        let store = AgentLaneStore()
        store.socketPath = Self.socket
        store.live = true
        store.lanes["chat-menu"] = AgentActivityLane(
            id: "chat-menu", name: "chat-menu", title: "Ship menu fix", peer: nil, parent: nil,
            state: .idle, since: Date().addingTimeInterval(-60), error: nil, unread: false, project: "cmux"
        )
        let chats = AgentPriorityChats(marks: AgentPriorityMarks(defaults: nil), stores: [store], checksFailing: { _ in false })
        let registry = ActionRegistry()
        registry.register(ActionDescriptor(id: SidebarPriorityRowActions.snooze, title: "Snooze", category: .sidebar))
        SidebarPriorityRowActions(chats: chats).bind(into: registry)
        let target = SidebarPriorityRowActions.target("chat-menu")
        let menu = NSMenu()
        ChatTriageActions.enrichPriorityChatMenu(menu, id: "chat-menu", registry: registry,
                                                 snoozeActionID: SidebarPriorityRowActions.snooze, target: target, chats: chats)
        let snoozeRoot = try #require(menu.items.first { $0.tag == SidebarPrioritySnoozeMenuTag.submenu })
        let subItems = try #require(snoozeRoot.submenu?.items.filter { !$0.isSeparatorItem })
        #expect(!subItems.isEmpty)
        for item in subItems {
            let payload = try #require(item.representedObject as? ActionMenuPayload)
            #expect(payload.id == SidebarPriorityRowActions.snooze)
            #expect(payload.target == target)
            #expect(payload.arguments[ChatTriageActions.triageArgument]?.stringValue != nil)
        }
        // Dispatching the "settle" token via runSnoozeInvocation routes through ChatTriageActions.
        let settleInv = ActionInvocation(target: target, arguments: [ChatTriageActions.triageArgument: .string("settle")], origin: .user)
        #expect(ChatTriageActions.runSnoozeInvocation(settleInv, chat: "chat-menu", chats: chats, window: nil, toasts: CmuxToastCenter()))
        #expect(chats.isSettled("chat-menu"))
    }
}
