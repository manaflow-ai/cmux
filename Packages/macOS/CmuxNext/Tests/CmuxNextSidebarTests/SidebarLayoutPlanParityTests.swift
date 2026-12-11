@testable import CmuxNextSidebar
import Testing

/// Parity of the layout planner moved to Rust (`sidebar_layout_plan`): the
/// Swift algorithms as they were before the move (a test-only copy, `Legacy`)
/// and the Rust-backed API answer the same on the same inputs.
@Suite struct SidebarLayoutPlanParityTests {
    typealias Doc = SidebarLayoutDocument

    static func item(_ id: String, _ ref: LayoutItemRef, label: Bool = true, span: Int? = nil, title: String? = nil) -> LayoutItem {
        LayoutItem(id: LayoutItemID(id), ref: ref, showsLabel: label, span: span, label: title)
    }

    static let workspaces = LayoutSection(id: Doc.workspacesSectionID, region: .middle, look: .list, content: .workspaces)
    static let retired = LayoutItemRef(kind: LayoutItemRef.builtInKind, value: "new_workspace")
    static let importSync = LayoutItemRef(kind: LayoutItemRef.builtInKind, value: "import_sync")

    /// Layouts every planner runs on: defaults, the old defaults, edited ones, built-in
    /// Home and App Store (with labels and spans), retired items, room sections, app sections.
    static let documents: [Doc] = {
        var edited = Legacy.railDefaults
        edited.sections[0].items.removeLast()
        var gridTouchedTop = Doc(sections: [
            LayoutSection(id: Doc.topSectionID, region: .top, look: .builtIn, items: [item("itm_x", .url("https://cmux.com"))]),
            workspaces, Legacy.gridBottomSection,
        ])
        gridTouchedTop.revision = 7
        let builtIns = Doc(sections: [
            LayoutSection(id: Doc.topSectionID, region: .top, look: .builtIn, items: [
                // A built-in with a stored label is left out: Rust re-adds it without the
                // label like the Swift did (Rust test the_app_ref_migration_re_adds_the_item_fresh_like_the_app),
                // and the app links the pinned FFI, which takes that fix at the next re-pin.
                item("itm_home", .builtIn(.home), label: false, span: 2),
                item("itm_x", .url("https://cmux.com"), title: "cmux"),
                item("itm_app_store", .builtIn(.appStore)),
                item("itm_nw", retired),
            ]),
            workspaces,
            LayoutSection(id: LayoutSectionID("sec_extra"), region: .bottom, look: .list, room: "work",
                          items: [item("itm_is", importSync), item("itm_home2", .builtIn(.home))]),
        ])
        let apps = Doc(sections: [
            LayoutSection(id: LayoutSectionID("sec_a"), region: .top, content: .app, contribution: "local/a#x"),
            LayoutSection(id: Doc.topSectionID, region: .top, look: .builtIn, items: [item("itm_a", .url("https://a")), item("itm_b", .url("https://b")), item("itm_c", .url("https://c"))]),
            workspaces,
            LayoutSection(id: LayoutSectionID("sec_room"), region: .bottom, room: "work", items: [item("itm_r", .url("https://r"))]),
            LayoutSection(id: LayoutSectionID("sec_b"), region: .bottom, content: .app, contribution: "local/b#x"),
            LayoutSection(id: LayoutSectionID("sec_c"), region: .bottom, content: .app, contribution: "local/c#x"),
        ])
        return [Doc.defaults, Legacy.railDefaults, Legacy.inlineBottomDefaults, edited, gridTouchedTop,
                Doc(sections: [workspaces, Legacy.minimalBottomSection]), builtIns, apps, Doc(sections: [workspaces])]
    }()

    static let refs: [LayoutItemRef] = [.app("cmux/home"), .builtIn(.home), .builtIn(.settings), .url("https://cmux.com"),
                                        .url("https://new"), .workspace("s:ws_1"), retired]

    @Test func migrationsMatch() {
        for document in Self.documents {
            for offering in [true, false] {
                #expect(document.layoutMigrationOps(offeringRecents: offering) == Legacy.layoutMigrationOps(document, offeringRecents: offering))
            }
            #expect(document.layoutMigrationOps == Legacy.layoutMigrationOps(document, offeringRecents: true))
        }
        #expect(!Legacy.railDefaults.layoutMigrationOps.isEmpty, "the corpus exercises a real migration")
    }

    @Test func addAndRemoveMatch() {
        for document in Self.documents {
            for ref in Self.refs {
                for region in SidebarRegion.allCases {
                    for look in SectionLook.allCases {
                        for label in [true, false] {
                            let rust = SidebarLayoutPlanner.add(ref, to: region, in: document, look: look, showsLabel: label,
                                                                newItem: LayoutItemID("itm_n"), newSection: LayoutSectionID("sec_n"))
                            let swift = Legacy.add(ref, to: region, in: document, look: look, showsLabel: label,
                                                   newItem: LayoutItemID("itm_n"), newSection: LayoutSectionID("sec_n"))
                            #expect(rust == swift, "\(ref) \(region) \(look) \(label)")
                        }
                    }
                }
                #expect(SidebarLayoutPlanner.remove(ref, in: document) == Legacy.remove(ref, in: document))
            }
        }
    }

    @Test func hiddenRowIndicesMatch() {
        for stored in Self.documents {
            for section in stored.sections where !section.items.isEmpty {
                // Every way to hide rows: each one alone, all but the first, none.
                var hides: [[LayoutItemID]] = section.items.map { [$0.id] } + [Array(section.items.dropFirst().map(\.id)), []]
                hides.append(section.items.map(\.id))
                for hidden in hides {
                    var projected = stored
                    if let s = projected.sections.firstIndex(where: { $0.id == section.id }) {
                        projected.sections[s].items.removeAll { hidden.contains($0.id) }
                    }
                    let excluded: [LayoutItemID?] = [nil] + section.items.map(\.id)
                    for index in [-1, 0, 1, 2, 3, 9, Int.max] {
                        for id in excluded {
                            #expect(stored.storedInsertionIndex(index, in: section.id, from: projected, excluding: id)
                                    == Legacy.storedInsertionIndex(stored, index, in: section.id, from: projected, excluding: id))
                        }
                        for id in section.items.map(\.id) {
                            let move = SidebarLayoutOp.itemMove(id, section: section.id, index: index)
                            #expect(move.translatingHiddenItemIndex(from: projected, to: stored)
                                    == Legacy.translating(move, from: projected, to: stored))
                        }
                    }
                    let other = SidebarLayoutOp.itemRemove(LayoutItemID("itm_x"))
                    #expect(other.translatingHiddenItemIndex(from: projected, to: stored) == other)
                }
                #expect(stored.storedInsertionIndex(2, in: LayoutSectionID("sec_missing"), from: stored) == 2)
            }
        }
    }

    @Test func regionMovesMatch() {
        for document in Self.documents {
            // Every shown order with one subject moved to each slot, hidden items left out.
            let shownBase = document.sections.map { section in
                var shown = section
                if shown.items.count > 2 { shown.items.remove(at: 1) }
                return shown
            }
            for (s, section) in shownBase.enumerated() {
                for target in shownBase.indices {
                    var shown = shownBase
                    let moved = shown.remove(at: s)
                    shown.insert(moved, at: min(target, shown.count))
                    #expect(SidebarRegionReorder.op(for: .section(section.id), shown: shown, document: document)
                            == Legacy.op(for: .section(section.id), shown: shown, document: document))
                }
                for (i, item) in section.items.enumerated() {
                    for t in shownBase.indices {
                        var shown = shownBase
                        guard let from = shown[s].items.firstIndex(where: { $0.id == item.id }) else { continue }
                        shown[s].items.remove(at: from)
                        shown[t].items.insert(item, at: min(i, shown[t].items.count))
                        #expect(SidebarRegionReorder.op(for: .item(item.id), shown: shown, document: document)
                                == Legacy.op(for: .item(item.id), shown: shown, document: document))
                    }
                }
                for region in SidebarRegion.allCases {
                    for before in [nil] + shownBase.map(\.id) {
                        #expect(SidebarRegionReorder.appSectionMove(section.id, to: region, before: before, shown: shownBase, document: document)
                                == Legacy.appSectionMove(section.id, to: region, before: before, shown: shownBase, document: document))
                    }
                }
            }
            #expect(SidebarRegionReorder.op(for: .item(LayoutItemID("itm_none")), shown: shownBase, document: document) == nil)
        }
    }
}

/// The Swift planner as it was before the move to Rust, kept only to check parity.
private enum Legacy {
    typealias Doc = SidebarLayoutDocument

    static func add(_ ref: LayoutItemRef, to region: SidebarRegion, in document: Doc, look: SectionLook, showsLabel: Bool,
                    newItem: LayoutItemID, newSection: LayoutSectionID) -> SidebarLayoutOp? {
        guard document.firstItem(with: ref) == nil else { return nil }
        let item = LayoutItem(id: newItem, ref: ref, showsLabel: showsLabel)
        let index = region == .top ? 0 : Int.max
        if let section = document.sections.first(where: { $0.region == region && $0.room == nil && $0.content == .items }) {
            return .itemAdd(item, section: section.id, index: index)
        }
        return .sectionAdd(LayoutSection(id: newSection, region: region, look: look, items: [item]), index: index)
    }

    static func remove(_ ref: LayoutItemRef, in document: Doc) -> SidebarLayoutOp? {
        document.firstItem(with: ref) == nil ? nil : .itemRemoveRef(ref)
    }

    static func storedInsertionIndex(_ stored: Doc, _ index: Int, in sectionID: LayoutSectionID,
                                     from projected: Doc, excluding id: LayoutItemID?) -> Int {
        guard let visible = projected.section(sectionID), let full = stored.section(sectionID) else { return index }
        let visibleRest = visible.items.filter { $0.id != id }
        let fullRest = full.items.filter { $0.id != id }
        guard visibleRest.count != fullRest.count else { return index }
        if visibleRest.indices.contains(index),
           let position = fullRest.firstIndex(where: { $0.id == visibleRest[index].id }) {
            return position
        }
        if let last = visibleRest.last, let position = fullRest.firstIndex(where: { $0.id == last.id }) {
            return position + 1
        }
        return fullRest.count
    }

    static func translating(_ op: SidebarLayoutOp, from projected: Doc, to stored: Doc) -> SidebarLayoutOp {
        guard case let .itemMove(id, section, index) = op else { return op }
        return .itemMove(id, section: section, index: storedInsertionIndex(stored, index, in: section, from: projected, excluding: id))
    }

    static func appSectionMove(_ id: LayoutSectionID, to region: SidebarRegion, before next: LayoutSectionID?,
                               shown: [LayoutSection], document: Doc) -> SidebarLayoutOp? {
        guard var section = document.section(id), section.content == .app,
              region == .top || region == .bottom else { return nil }
        section.region = region
        var sections = shown.filter { $0.id != id }
        let index = next.flatMap { next in sections.firstIndex { $0.id == next } } ?? sections.count
        sections.insert(section, at: index)
        return op(for: .section(id), shown: sections, document: document)
    }

    static func op(for subject: SidebarRegionDragSubject, shown: [LayoutSection], document: Doc) -> SidebarLayoutOp? {
        switch subject {
        case let .item(id):
            guard let (t, p) = SidebarLayoutReducer.locate(id, in: shown),
                  let target = document.sections.first(where: { $0.id == shown[t].id }) else { return nil }
            let rest = target.items.filter { $0.id != id }
            let next = shown[t].items.dropFirst(p + 1).lazy.compactMap { item in rest.firstIndex { $0.id == item.id } }.first
            return .itemMove(id, section: target.id, index: next ?? rest.count)
        case let .section(id):
            guard let p = shown.firstIndex(where: { $0.id == id }) else { return nil }
            let region = shown[p].region
            let rest = document.sections.filter { $0.region == region && $0.id != id }
            let next = shown.dropFirst(p + 1).lazy.filter { $0.region == region }
                .compactMap { section in rest.firstIndex { $0.id == section.id } }.first
            return .sectionMove(id, region: region, index: next ?? rest.count)
        }
    }

    static func sectionsMigrationOps(_ document: Doc) -> [SidebarLayoutOp] {
        let top = Doc.topSectionID, bottom = Doc.bottomSectionID
        let profileFooter: [SidebarLayoutOp] = [
            .sectionUpdate(bottom, SectionPatch(layout: .inline, align: .leading, columns: .clear)),
            .itemRemove(LayoutItemID("itm_settings")),
            .itemRemove(LayoutItemID("itm_account")),
            .itemAdd(LayoutItem(id: LayoutItemID("itm_account"), ref: .builtIn(.account), showsLabel: false), section: bottom, index: 0),
        ]
        if document.sections == inlineBottomDefaults.sections || document.section(bottom) == gridBottomSection { return profileFooter }
        if document.section(bottom) == minimalBottomSection { return [.itemRemove(LayoutItemID("itm_settings"))] }
        guard document.sections == railDefaults.sections else { return [] }
        return [
            .itemRemove(LayoutItemID("itm_history")),
            .itemRemove(LayoutItemID("itm_notifications")),
            .itemRemove(LayoutItemID("itm_customize")),
            .sectionUpdate(top, SectionPatch(maxRows: .clear)),
        ] + profileFooter
    }

    static let minimalBottomSection = LayoutSection(
        id: Doc.bottomSectionID, region: .bottom, look: .builtIn,
        arrangement: SectionArrangement(layout: .inline, align: .leading), items: [
            LayoutItem(id: LayoutItemID("itm_account"), ref: .builtIn(.account), showsLabel: false),
            LayoutItem(id: LayoutItemID("itm_settings"), ref: .builtIn(.settings), showsLabel: false),
        ])

    static let gridBottomSection = LayoutSection(
        id: Doc.bottomSectionID, region: .bottom, look: .builtIn,
        arrangement: SectionArrangement(layout: .grid, align: .fill, columns: 8), items: [
            LayoutItem(id: LayoutItemID("itm_settings"), ref: .builtIn(.settings), span: 7),
            LayoutItem(id: LayoutItemID("itm_account"), ref: .builtIn(.account), showsLabel: false, span: 1),
        ])

    static let inlineBottomDefaults = Doc(sections: [
        LayoutSection(id: Doc.topSectionID, region: .top, look: .builtIn,
                      items: [LayoutItem(id: LayoutItemID("itm_home"), ref: .builtIn(.home)),
                              LayoutItem(id: LayoutItemID("itm_app_store"), ref: .builtIn(.appStore)),
                              LayoutItem(id: LayoutItemID("itm_app_coderouter"), ref: .app("cmux/coderouter"))]),
        LayoutSection(id: Doc.workspacesSectionID, region: .middle, look: .list, content: .workspaces),
        LayoutSection(id: Doc.bottomSectionID, region: .bottom, look: .builtIn,
                      arrangement: SectionArrangement(layout: .inline, align: .fill), items: [
                          LayoutItem(id: LayoutItemID("itm_settings"), ref: .builtIn(.settings)),
                          LayoutItem(id: LayoutItemID("itm_account"), ref: .builtIn(.account), showsLabel: false),
                      ]),
    ])

    static let railDefaults = Doc(sections: [
        LayoutSection(id: Doc.topSectionID, region: .top, look: .builtIn, maxRows: 4,
                      items: [LayoutItem(id: LayoutItemID("itm_home"), ref: .builtIn(.home)),
                              LayoutItem(id: LayoutItemID("itm_app_store"), ref: .builtIn(.appStore)),
                              LayoutItem(id: LayoutItemID("itm_history"), ref: .builtIn(.history)),
                              LayoutItem(id: LayoutItemID("itm_notifications"), ref: .builtIn(.notifications)),
                              LayoutItem(id: LayoutItemID("itm_settings"), ref: .builtIn(.settings)),
                              LayoutItem(id: LayoutItemID("itm_customize"), ref: .builtIn(.customize)),
                              LayoutItem(id: LayoutItemID("itm_app_coderouter"), ref: .app("cmux/coderouter"))]),
        LayoutSection(id: Doc.workspacesSectionID, region: .middle, look: .list, content: .workspaces),
        LayoutSection(id: Doc.bottomSectionID, region: .bottom, look: .builtIn,
                      arrangement: SectionArrangement(layout: .inline, align: .fill), items: [
                          LayoutItem(id: LayoutItemID("itm_account"), ref: .builtIn(.account), showsLabel: false),
                      ]),
    ])

    static func appRefMigrationOps(_ document: Doc) -> [SidebarLayoutOp] {
        var ops: [SidebarLayoutOp] = []
        for section in document.sections {
            for (index, item) in section.items.enumerated() {
                guard let builtIn = item.ref.builtIn, let app = Doc.firstPartyApps[builtIn] else { continue }
                ops.append(.itemRemove(item.id))
                ops.append(.itemAdd(LayoutItem(id: item.id, ref: .app(app), showsLabel: item.showsLabel, span: item.span),
                                    section: section.id, index: index))
            }
        }
        return ops
    }

    static func retiredItemOps(_ document: Doc) -> [SidebarLayoutOp] {
        document.sections.flatMap(\.items)
            .filter { $0.ref.kind == LayoutItemRef.builtInKind && ["new_workspace", "import_sync"].contains($0.ref.value) }
            .map { .itemRemove($0.id) }
    }

    static func layoutMigrationOps(_ document: Doc, offeringRecents: Bool) -> [SidebarLayoutOp] {
        let sections = sectionsMigrationOps(document)
        let appRefs = appRefMigrationOps(applying(document, sections))
        let earlier = offeringRecents ? sections + appRefs + applying(document, sections + appRefs).recentsMigrationOps : sections + appRefs
        return earlier + retiredItemOps(applying(document, earlier))
    }

    static func applying(_ document: Doc, _ ops: [SidebarLayoutOp]) -> Doc {
        var result = document
        for op in ops {
            guard case .success(let next) = SidebarLayoutReducer.reduce(result, op) else { return document }
            result = next
        }
        return result
    }
}
