import Foundation
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextApps
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextSidebar

/// Sidebar section actions (plans/cmux-next/sidebar-sections.md 6): each
/// turns into one layout op for `SidebarLayoutService`. Right-click menus
/// pass the item or section as the target; the palette asks for it; the CLI
/// names it (`sidebar-section:sec_…`, `sidebar-item:itm_…` or a built-in
/// name such as `sidebar-item:home`).
enum SidebarSectionHandlers {
    /// App Store Features' Sidebar cards (edit mode's Add Items): the built-in items beside the
    /// Chief's own card. Get is Add to Sidebar, Remove takes every such item out.
    static func storeItems(chief: SettingsAppFeatures.SidebarItems?, document: @escaping @MainActor () -> SidebarLayoutDocument,
                           registry: ActionRegistry) -> SettingsAppFeatures.SidebarItems {
        // Every sidebar item the Features tab lists but the Chief's, so a new card needs no change here.
        let items = Set(AppFeature.catalog.compactMap(\.sidebarItem)).subtracting([SidebarBuiltIn.chief.rawValue])
        return .init(names: items.union(chief?.names ?? []), isShown: { name in
            guard items.contains(name) else { return chief?.isShown(name) == true }
            // Home is an app now (R63), as Add to Sidebar adds it.
            guard let builtIn = SidebarBuiltIn(rawValue: name) else { return false }
            return document().firstItem(with: SidebarLayoutDocument.firstPartyApps[builtIn].map(LayoutItemRef.app) ?? .builtIn(builtIn)) != nil
        }, set: { [weak registry] name, on in
            guard items.contains(name) else { return chief?.set(name, on) == true }
            let invocation = on ? ActionInvocation(arguments: ["item": .string(name)], origin: .user)
                : ActionInvocation(target: ActionTargetRef(kind: .sidebarItem, id: name), origin: .user)
            return registry?.perform(on ? "sidebar.item.add" : "sidebar.item.removeEverywhere", invocation: invocation) == true
        })
    }

    /// The Chief item's way into the App; `conversation`: the Chief's conversation now (Home's).
    static func chiefHost(_ services: AppServices, conversation: (() -> String?)? = nil) -> ChiefSidebar.Host {
        let conversation = conversation ?? { TopHomePageView.chief(services.home) }
        return .init(conversation: conversation, chiefHost: { services.agentTabs.chiefHost },
            tab: { services.agentTabs.tab(showing: $0, host: $1) }, reveal: { services.revealTab($0) },
            openWorkspace: { session, host in try services.chatsOpener.pending.work(services.registry) { try AgentSessionWorkspace.open(session: session, name: nil, cwd: nil, host: host, focus: true, services: services) } },
            openRight: { services.agentTabs.openRight?($0, $1, $2) ?? false },
            keeps: { [weak services] in await services?.agentTabs.chiefHomes?.keeps(session: $0, host: $1) ?? false },
            openSidePanel: { [weak services] in services.map { $0.chiefSidePanel.open(host: $0) } ?? false },
            // The Chief item dots exactly when Home dots its conversation (unread or Mark as Unread, never muted).
            unread: { ChiefSidebar.isUnread(conversation(), in: services.home.groupMuting) })
    }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let layout = context.services.sidebarLayout
        let services = context.services
        let sidebarDoc = services.sidebarDoc
        ChiefSidebar.shared.bind(into: registry, host: chiefHost(services))
        // Agent chats on other machines are not sidebar rows (Lawrence 2026-10-26): only the Labs Hosts section
        // (`labs.hostsSidebar`, off by default) binds `RemoteMachinesSidebar`, per window, never in the document.
        SettingsAppFeatures.sidebarItems = storeItems(chief: SettingsAppFeatures.sidebarItems, document: { layout.document }, registry: registry)
        // Item adds and removes are undo steps (P4) through the one pin path,
        // named as the menu showed them.
        func bind(_ id: ActionID, undoable: Bool = false, unavailable: @escaping @MainActor () -> String? = { nil },
                  _ run: @escaping @MainActor (ActionInvocation, SidebarLayoutDocument) throws -> SidebarLayoutOp?) {
            // With the sidebar document every band edit is a document op (SidebarDocument.sendLayout), never an
            // edit of the older layout owner: that owner would confirm a change the document never sees.
            registry.bind(id, unavailable: { sidebarDoc.isActive ? unavailable() : layout.unavailableReason ?? unavailable() },
                          invoke: { [weak registry] invocation in
                do {
                    guard let op = try run(invocation, layout.document) else { return }
                    let title = registry?.action(for: id)?.targetTitle?(invocation) ?? registry?.descriptor(for: id)?.title ?? ""
                    // Every user's band edit is one undo step with the document (its inverse comes back from the daemon).
                    if try sidebarDoc.sendLayout([op], over: layout.document, title: title, undoable: invocation.origin == .user) {
                        return
                    }
                    guard undoable, registry != nil else { return try layout.send(op) }
                    try PinCommands(context: context).sendLayout(op, title: title, origin: invocation.origin)
                } catch {
                    registry?.refuse(RefusalStrings.describe(error))
                }
            })
        }
        let home = SidebarLayoutDocument.homeRef
        bind("sidebar.home.add", undoable: true, unavailable: { layout.document.firstItem(with: home) == nil ? nil : SidebarSectionStrings.homeAlreadyShown }) { _, doc in
            SidebarLayoutPlanner.add(home, in: doc)
        }
        bind("sidebar.home.remove", undoable: true, unavailable: { layout.document.firstItem(with: home) != nil ? nil : SidebarSectionStrings.homeNotShown }) { _, doc in
            SidebarLayoutPlanner.remove(home, in: doc)
        }
        bind("sidebar.item.add", undoable: true) { invocation, doc in
            guard let name = invocation["item"]?.stringValue?.trimmingCharacters(in: .whitespaces) else {
                throw ActionFailure(message: SidebarSectionStrings.noSuchItem)
            }
            // Any workspace or app goes in the top rows ("Add to Top", P1), or the named section.
            if let ref = try SidebarSectionResolve.workspaceOrApp(name, machines: context.services.machines) {
                // A workspace's name is stored with its item, for when it is closed.
                let label = WorkspaceLayoutRefs(machines: context.services.machines).workspace(for: ref)?.0.displayName
                if let sectionName = invocation["section"]?.stringValue, !sectionName.isEmpty {
                    let section = try SidebarSectionResolve.section(sectionName, in: doc)
                    return .itemAdd(LayoutItem(id: .mint(), ref: ref, label: label), section: section.id, index: Int.max)
                }
                guard let op = doc.addToTopOp(ref, label: label) else { throw ActionFailure(message: SidebarSectionStrings.alreadyOnTop) }
                return op
            }
            // An http(s) address adds a link: its row opens the page and draws the page's favicon once a tab has shown it.
            if let link = SidebarSectionResolve.link(name) {
                if let sectionName = invocation["section"]?.stringValue, !sectionName.isEmpty {
                    let section = try SidebarSectionResolve.section(sectionName, in: doc)
                    return .itemAdd(LayoutItem(id: .mint(), ref: link), section: section.id, index: Int.max)
                }
                guard let op = doc.addToTopOp(link) else { throw ActionFailure(message: SidebarSectionStrings.alreadyOnTop) }
                return op
            }
            guard let builtIn = SidebarBuiltIn(rawValue: name) else { throw ActionFailure(message: SidebarSectionStrings.noSuchItem) }
            // Home and the App Store are apps now (R63/R64).
            let ref = SidebarLayoutDocument.firstPartyApps[builtIn].map(LayoutItemRef.app) ?? LayoutItemRef.builtIn(builtIn)
            // One Chief: one placed already, drawn before its echo too (a second quick drag in, Get in another window), is
            // kept. Its item id is the Chief's own (`chiefItemID`): the daemon refuses a second one in any race.
            if ref == .builtIn(.chief), sidebarDoc.store?.placesItem(with: ref) == true { return nil }
            let id: LayoutItemID = ref == .builtIn(.chief) ? SidebarLayoutDocument.chiefItemID : .mint()
            if let sectionName = invocation["section"]?.stringValue, !sectionName.isEmpty {
                let section = try SidebarSectionResolve.section(sectionName, in: doc)
                return .itemAdd(LayoutItem(id: id, ref: ref), section: section.id, index: Int.max)
            }
            // The account shows as its avatar (no label) by default.
            return SidebarLayoutPlanner.add(ref, to: builtIn == .settings || builtIn == .account ? .bottom : .top, in: doc,
                                            showsLabel: builtIn != .account, newItem: id)
        }
        // Edit mode (SidebarView+EditItems): the window's sidebar wiggles, or stops.
        registry.bind("sidebar.edit") { services.windows.active?.sidebar.container.toggleEditingItems() }
        bind("sidebar.item.remove", undoable: true) { invocation, doc in
            .itemRemove(try SidebarSectionResolve.item(invocation.target, in: doc, document: sidebarDoc.store).id)
        }
        bind("sidebar.item.removeEverywhere", undoable: true) { invocation, doc in
            .itemRemoveRef(try SidebarSectionResolve.item(invocation.target, in: doc, document: sidebarDoc.store).ref)
        }
        // In Pinned the menu reads Unpin Workspace on a workspace, Unpin on anything else (Leo 2026-11-29); on a top row, Remove from Top.
        ActionTargetTitles.set("sidebar.item.remove", in: registry) { invocation in
            let doc = layout.document
            guard let item = try? SidebarSectionResolve.item(invocation.target, in: doc, document: sidebarDoc.store), let (s, _) = doc.locate(item.id) else { return nil }
            if doc.sections[s].id == SidebarLayoutDocument.pinnedSectionID { return item.ref.kind == LayoutItemRef.workspaceKind ? PinStrings.unpinWorkspace : PinStrings.unpin }
            return doc.sections[s].region == .top ? PinStrings.removeFromTop : nil
        }
        // Hide is app-level state owned by the app platform (D55): the
        // sidebar forwards to its `app.hide` action and changes no layout.
        registry.bind("sidebar.item.hideApp", run: { [weak registry] invocation in
            guard let app = try SidebarSectionResolve.owningApp(invocation.target, in: layout.document, document: sidebarDoc.store) else {
                throw ActionFailure(message: SidebarSectionStrings.notAnApp)
            }
            guard let registry, registry.action(for: "app.hide") != nil else { throw ActionFailure.needsAppCapability("app.hide") }
            _ = registry.perform("app.hide", invocation: ActionInvocation(arguments: ["app": .string(app)], origin: invocation.origin))
        })
        // The bottom slot draws app sections. Generic item sections remain unavailable (cx-n0i9);
        // new and moved item sections go above the workspaces.
        bind("sidebar.section.add") { invocation, _ in
            let region = invocation["region"]?.stringValue.flatMap(SidebarRegion.init(rawValue:)) ?? .top
            guard region != .bottom else { throw ActionFailure(message: SidebarSectionStrings.noBottomArea) }
            let title = invocation["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            return .sectionAdd(LayoutSection(id: .mint(), title: title ?? SidebarSectionStrings.untitledSection, region: region, look: .list),
                               index: region == .middle ? 0 : Int.max)
        }
        // The Team section (team Cloud sessions, CloudTeamFeature) is a bottom app section the app draws itself.
        bind("cloud.team.showSection", unavailable: { services.cloud.isSignedIn ? nil : CloudTeamStrings.signedOut }) { _, doc in
            guard !doc.sections.contains(where: { $0.contribution == CloudTeamFeature.contribution }) else { return nil }
            return .sectionAdd(LayoutSection(id: .mint(), title: CloudTeamStrings.sectionTitle, region: .bottom, look: .list,
                                             content: .app, contribution: CloudTeamFeature.contribution), index: Int.max)
        }
        bind("sidebar.section.rename") { invocation, doc in
            let section = try SidebarSectionResolve.section(invocation.target, in: doc)
            let title = invocation["title"]?.stringValue ?? ""
            return .sectionUpdate(section.id, SectionPatch(title: title.isEmpty ? .clear : .set(title)))
        }
        let moves: [(ActionID, SidebarRegion)] = [("sidebar.section.moveToTop", .top), ("sidebar.section.moveToScrolling", .middle)]
        for (id, region) in moves {
            bind(id) { invocation, doc in
                let section = try SidebarSectionResolve.section(invocation.target, in: doc)
                return .sectionMove(section.id, region: region, index: region == .middle ? 0 : Int.max)
            }
        }
        let looks: [(ActionID, SectionLook)] = [("sidebar.section.useBuiltInLook", .builtIn), ("sidebar.section.useListLook", .list)]
        for (id, look) in looks {
            bind(id) { invocation, doc in
                .sectionUpdate(try SidebarSectionResolve.section(invocation.target, in: doc).id, SectionPatch(look: look))
            }
        }
        let layouts: [(ActionID, SectionArrangement.Layout)] = [("sidebar.section.layoutList", .list),
                                                                ("sidebar.section.layoutInline", .inline), ("sidebar.section.layoutGrid", .grid)]
        for (id, kind) in layouts {
            bind(id) { invocation, doc in
                .sectionUpdate(try SidebarSectionResolve.section(invocation.target, in: doc).id, SectionPatch(layout: kind))
            }
        }
        bind("sidebar.section.setAlignment") { invocation, doc in
            let section = try SidebarSectionResolve.section(invocation.target, in: doc)
            let align = invocation["align"]?.stringValue.flatMap(SectionArrangement.Alignment.init(rawValue:)) ?? .leading
            return .sectionUpdate(section.id, SectionPatch(align: align))
        }
        bind("sidebar.section.setGap") { invocation, doc in
            let section = try SidebarSectionResolve.section(invocation.target, in: doc)
            return .sectionUpdate(section.id, SectionPatch(gap: invocation["gap"]?.intValue.map(OptionalUpdate.set) ?? .clear))
        }
        bind("sidebar.section.setColumns") { invocation, doc in
            let section = try SidebarSectionResolve.section(invocation.target, in: doc)
            let columns = invocation["columns"]?.intValue ?? 0
            return .sectionUpdate(section.id, SectionPatch(columns: columns == 0 ? .clear : .set(columns)))
        }
        bind("sidebar.item.toggleLabel") { invocation, doc in
            let item = try SidebarSectionResolve.item(invocation.target, in: doc, document: sidebarDoc.store)
            // Labels can be hidden only on a line (inline arrangement).
            guard let (s, _) = doc.locate(item.id), doc.sections[s].arrangement.layout == .inline else {
                throw ActionFailure(message: SidebarSectionStrings.labelsOnlyOnALine)
            }
            return .itemUpdate(item.id, showsLabel: !item.showsLabel)
        }
        bind("sidebar.section.toggleTitle") { invocation, doc in
            let section = try SidebarSectionResolve.section(invocation.target, in: doc)
            return .sectionUpdate(section.id, SectionPatch(showsTitle: !section.showsTitle))
        }
        bind("sidebar.section.toggleSpaceScope") { [weak services = context.services] invocation, doc in
            let section = try SidebarSectionResolve.section(invocation.target, in: doc)
            guard section.room == nil else { return .sectionUpdate(section.id, SectionPatch(room: .clear)) }
            let room = services?.windows.active?.state.profileID.rawValue
            return room.map { .sectionUpdate(section.id, SectionPatch(room: .set($0))) }
        }
        bind("sidebar.section.setMaxRows") { invocation, doc in
            let section = try SidebarSectionResolve.section(invocation.target, in: doc)
            let rows = invocation["rows"]?.intValue ?? 0
            return .sectionUpdate(section.id, SectionPatch(maxRows: rows == 0 ? .clear : .set(rows)))
        }
        bind("sidebar.section.remove") { invocation, doc in
            .sectionRemove(try SidebarSectionResolve.section(invocation.target, in: doc).id)
        }
        bind("sidebar.layout.reset") { _, _ in .reset }
        // Collapse is this window's view state: no layout op.
        registry.bind("sidebar.section.toggleCollapsed", run: { [weak services = context.services] invocation in
            guard let model = services?.windows.active?.sidebar.model else { return }
            let section = try SidebarSectionResolve.section(invocation.target, in: model.layout)
            model.apply(.toggleLayoutSection(section.id))
        })
    }
}

/// Resolves a section or item named by a target or an argument.
enum SidebarSectionResolve {
    static func section(_ target: ActionTargetRef?, in doc: SidebarLayoutDocument) throws -> LayoutSection {
        guard let target, target.kind == .sidebarSection else { throw ActionFailure(message: SidebarSectionStrings.noSuchSection) }
        return try section(target.id, in: doc)
    }

    /// The link ref `text` names: an http or https address with a host, else nil.
    static func link(_ text: String) -> LayoutItemRef? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return .url(text)
    }

    /// By id, else by exact title.
    static func section(_ name: String, in doc: SidebarLayoutDocument) throws -> LayoutSection {
        if let section = doc.section(LayoutSectionID(name)) ?? doc.sections.first(where: { $0.title == name }) { return section }
        throw ActionFailure(message: SidebarSectionStrings.noSuchSection)
    }

    /// The app an item or section target belongs to (an app item's app, an
    /// app section's contribution owner), or nil.
    static func owningApp(_ target: ActionTargetRef?, in doc: SidebarLayoutDocument, document: SidebarDocStore?) throws -> String? {
        switch target?.kind {
        case .sidebarSection?: try section(target, in: doc).owningAppID
        default: try item(target, in: doc, document: document).owningAppID
        }
    }

    /// The ref `workspace:<id>` or `app:<publisher>/<name>` names, nil for
    /// another text. A workspace is named by its qualified `<session>:ws_…`
    /// id, its `ws_…` id or its sidebar id, and must be open.
    @MainActor static func workspaceOrApp(_ text: String, machines: MachineRegistry) throws -> LayoutItemRef? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let kind = text[..<colon], value = String(text[text.index(after: colon)...])
        switch kind {
        case "app":
            guard value.contains("/"), !value.hasPrefix("/"), !value.hasSuffix("/") else { throw ActionFailure(message: SidebarSectionStrings.noSuchItem) }
            return .app(value)
        case "workspace":
            let refs = WorkspaceLayoutRefs(machines: machines)
            if refs.workspace(for: .workspace(value)) != nil { return .workspace(value) }
            let found = machines.allWorkspaces.first { $0.0.id == value || $0.0.resourceID?.rawValue == value }
            guard let found, let ref = refs.ref(for: found.0, on: found.1) else { throw ActionFailure(message: SidebarSectionStrings.noSuchItem) }
            return ref
        default:
            return nil
        }
    }

    /// By item id, else by built-in name (`home`). The bands' layout first, then the sidebar document at any
    /// depth (`placed`, the app's own `document` while active): a Chief moved into a group or a machine list is no band item.
    static func item(_ target: ActionTargetRef?, in doc: SidebarLayoutDocument, document: SidebarDocStore?) throws -> LayoutItem {
        guard let target, target.kind == .sidebarItem else { throw ActionFailure(message: SidebarSectionStrings.noSuchItem) }
        let placed = document.flatMap { $0.isActive ? $0 : nil }
        let id = LayoutItemID(target.id)
        if let item = doc.item(id) ?? placed?.placedItem(id) { return item }
        if let builtIn = SidebarBuiltIn(rawValue: target.id) {
            // Home and the App Store are app items now (R63/R64); their names still name them.
            let ref = SidebarLayoutDocument.firstPartyApps[builtIn].map(LayoutItemRef.app) ?? .builtIn(builtIn)
            if let item = doc.firstItem(with: ref) ?? placed?.placedItem(with: ref) { return item }
        }
        throw ActionFailure(message: SidebarSectionStrings.noSuchItem)
    }
}
