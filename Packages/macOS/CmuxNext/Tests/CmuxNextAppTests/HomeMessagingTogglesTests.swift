import AppKit
import CmuxHomeCore
import CmuxNextActions
@testable import CmuxNextAgentLanes
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextApp
@testable import CmuxNextHome
@testable import CmuxNextHomeEngine
import CmuxNextHomeModel
import CmuxNextSettings
import Foundation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows)
struct HomeMessagingTogglesTests {
    static func tunables(
        topLeftButtons: Bool = false,
        multipleChiefs: Bool = false,
        peopleMessaging: Bool = false,
        loneRail: Bool = false
    ) -> TunableStore {
        let store = TunableStore()
        store.register(HomeTunables.all + HomeTunables.messagingControls)
        store.activate(file: nil)
        store.set(HomeTunables.topLeftButtons.key, .bool(topLeftButtons))
        store.set(HomeTunables.multipleChiefs.key, .bool(multipleChiefs))
        store.set(HomeTunables.peopleMessaging.key, .bool(peopleMessaging))
        store.set(HomeTunables.loneConversationRail.key, .bool(loneRail))
        return store
    }

    private static func row(_ id: String, kind: ConversationSummary.Kind, title: String) -> InboxRow {
        let me = Participant(id: ParticipantID("user_me"), kind: .human, displayName: "Me")
        let peer: Participant = switch kind {
        case .chief: Participant(id: ParticipantID("agent_\(id)"), kind: .agent, displayName: title, agentClass: .chief)
        case .direct: Participant(id: ParticipantID("user_\(id)"), kind: .human, displayName: title)
        case .group: Participant(id: ParticipantID("user_\(id)"), kind: .human, displayName: title)
        }
        let participants = kind == .group
            ? [me, peer, Participant(id: ParticipantID("user_\(id)_2"), kind: .human, displayName: "Other")]
            : [me, peer]
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let summary = ConversationSummary(id: ConversationID(id), title: title, participants: participants,
                                          lastSeq: 1, createdAt: at, updatedAt: at)
        var mirror = HomeMirror()
        _ = mirror.apply(inbox: InboxSnapshot(me: me, conversations: [summary], rev: 1))
        return mirror.inboxRows(log: IntentLog())[0]
    }

    @Test func allThreeTogglesAreRegisteredInDebugSettingsAndDefaultOff() throws {
        let byKey = Dictionary(uniqueKeysWithValues: TunableCatalog.all.map { ($0.key, $0) })
        for tunable in [HomeTunables.topLeftButtons, HomeTunables.multipleChiefs, HomeTunables.peopleMessaging] {
            let descriptor = try #require(byKey[tunable.key], "missing \(tunable.key) from TunableCatalog.all")
            #expect(descriptor.defaultValue == .bool(false), "\(tunable.key) must default to false")
        }
    }

    @Test func topLeftButtonsAreHiddenAndListStaysFoldedByDefaultUntilDebugToggleTurnsOn() throws {
        _ = NSApplication.shared
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let suite = "cmux.tests.homeMessagingToggles.topLeft.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let widths = HomeSidebarWidth(defaults: defaults)
        widths.listShown = true

        let list = HomeSidebarView(frame: NSRect(x: 0, y: 0, width: 320, height: 600))
        list.update(HomeLoneChiefRailTests.model(chiefs: 3))
        let split = HomeSidebarSplitView(sidebar: list, content: NSView(), widths: widths)
        split.windowKey = { "toggles" }
        let store = Self.tunables(topLeftButtons: false)
        split.tunables = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = split
        split.layoutSubtreeIfNeeded()

        #expect(split.chatColumn.chats.isHidden, "Chats button must hide when topLeftButtons is off")
        #expect(split.chatColumn.compose.isHidden, "Compose button must hide when topLeftButtons is off")
        #expect(!split.showsList && split.sidebarWidth == 0, "list must stay folded when topLeftButtons is off")

        // Attempting to show while disabled stays folded.
        split.showsList = true
        split.layoutSubtreeIfNeeded()
        #expect(!split.showsList && split.sidebarWidth == 0)

        // Turning the Debug Setting on shows both buttons and allows opening the list.
        store.set(HomeTunables.topLeftButtons.key, .bool(true))
        split.tunables = store
        split.layoutSubtreeIfNeeded()
        #expect(!split.chatColumn.chats.isHidden, "Chats button should show once topLeftButtons is on")
        #expect(!split.chatColumn.compose.isHidden, "Compose button should show once topLeftButtons is on")
        #expect(split.showsList && split.sidebarWidth > 0, "saved open list should show once topLeftButtons is on")
    }

    @Test func visibleRowsAndContactsRespectMultipleChiefsAndPeopleMessagingIndependently() {
        let main = Self.row("c_main", kind: .chief, title: "Chief")
        let extra = Self.row("c_extra", kind: .chief, title: "Release Chief")
        let dm = Self.row("c_dm", kind: .direct, title: "Austin")
        let group = Self.row("c_group", kind: .group, title: "Team")
        let all = [main, extra, dm, group]

        let bothOff = HomeMessagingPolicy.visibleRows(all, mainChief: main.id, multipleChiefs: false, peopleMessaging: false)
        #expect(bothOff.map(\.id) == [main.id])

        let onlyMultiChief = HomeMessagingPolicy.visibleRows(all, mainChief: main.id, multipleChiefs: true, peopleMessaging: false)
        #expect(onlyMultiChief.map(\.id) == [main.id, extra.id])

        let onlyPeople = HomeMessagingPolicy.visibleRows(all, mainChief: main.id, multipleChiefs: false, peopleMessaging: true)
        #expect(onlyPeople.map(\.id) == [main.id, dm.id, group.id])

        let bothOn = HomeMessagingPolicy.visibleRows(all, mainChief: main.id, multipleChiefs: true, peopleMessaging: true)
        #expect(bothOn.map(\.id) == [main.id, extra.id, dm.id, group.id])

        let contacts = [
            HomeContact(id: ParticipantID("agent_1"), name: "Chief", source: .agent),
            HomeContact(id: ParticipantID("agent_2"), name: "Release Chief", source: .agent),
            HomeContact(id: ParticipantID("user_1"), name: "Austin", source: .team),
            HomeContact(id: ParticipantID("user_2"), name: "Leo", source: .connection),
        ]
        #expect(HomeMessagingPolicy.visibleContacts(contacts, multipleChiefs: false, peopleMessaging: false).map(\.name) == ["Chief"])
        #expect(HomeMessagingPolicy.visibleContacts(contacts, multipleChiefs: true, peopleMessaging: false).map(\.name) == ["Chief", "Release Chief"])
        #expect(HomeMessagingPolicy.visibleContacts(contacts, multipleChiefs: false, peopleMessaging: true).map(\.name) == ["Chief", "Austin", "Leo"])
    }

    @Test func menusHideNewChiefAndMessagingItemsWhenUnavailable() {
        let registry = ActionRegistry(catalog: [
            ActionDescriptor(id: "home.newMessage", title: "New Message", category: .window),
            ActionDescriptor(id: "home.newChief", title: "New Chief…", category: .window),
            ActionDescriptor(id: "home.createChannel", title: "New Channel…", category: .window),
            ActionDescriptor(id: "home.stopChief", title: "Stop Chief", category: .window),
        ])
        registry.bind("home.newMessage", unavailable: { HomeMessagingPolicy.peopleMessagingDisabledMessage }, invoke: { _ in })
        registry.bind("home.newChief", unavailable: { HomeMessagingPolicy.multipleChiefsDisabledMessage }, invoke: { _ in })
        registry.bind("home.createChannel", unavailable: { HomeMessagingPolicy.peopleMessagingDisabledMessage }, invoke: { _ in })
        registry.bind("home.stopChief", invoke: { _ in })

        let backgroundTitles = HomePageMenus.backgroundMenu(registry: registry).items.map(\.title)
        #expect(!backgroundTitles.contains("New Message"))
        #expect(!backgroundTitles.contains("New Chief…"))
        #expect(!backgroundTitles.contains("New Channel…"))

        let tools = ChiefPaneTools(registry: registry)
        let actionTitles = tools.actionsMenu()?.items.map(\.title) ?? []
        #expect(actionTitles.contains("Stop Chief"))
        #expect(!actionTitles.contains("New Chief…"))
    }

    @Test func chiefProfilePagePolicyFiltersListAndStripsChiefsTool() {
        let payload: CmuxNextSettings.JSONValue = .object([
            "chiefs": .array([
                .object(["id": .string("agent_mux"), "is_default": .bool(true), "tools": .array([.string("browser"), .string("chiefs")])]),
                .object(["id": .string("agent_extra"), "is_default": .bool(false), "tools": .array([.string("browser")])]),
            ]),
        ])
        let filtered = ChiefProfilePagePolicy.filter(payload, operation: "chief.profile.list")
        #expect(filtered.objectValue?["can_create"]?.boolValue == false)
        let kept = filtered.objectValue?["chiefs"]?.arrayValue ?? []
        #expect(kept.count == 1)
        #expect(kept.first?.objectValue?["id"]?.stringValue == "agent_mux")
        let tools = kept.first?.objectValue?["tools"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(tools == ["browser"])

        let main = Self.row("c_main", kind: .chief, title: "Chief")
        let dm = Self.row("c_dm", kind: .direct, title: "Austin")
        #expect(ChiefProfilePagePolicy.allowsConversation(main.id, rows: [main, dm], visible: [main]))
        #expect(!ChiefProfilePagePolicy.allowsConversation(dm.id, rows: [main, dm], visible: [main]))
    }
}
