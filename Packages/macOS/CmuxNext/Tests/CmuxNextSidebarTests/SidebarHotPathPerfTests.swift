import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// Measures and verifies parity of the three optimized sidebar hot paths:
/// 1. Workspace row patches (`patchWorkspaces` -> `patchRowsNow`) with pinned blocks, session tree parents, and settleFinished.
/// 2. Workspace switch / RenderState builds (`SidebarView.RenderState` + `SidebarView.renderNow` + `resolvedItemInfo`).
/// 3. Pinned block in-place ticks (`SidebarListView.patchBlocks` + single-pass `blockLayouts`).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarHotPathPerfTests {
    private static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    private static func makeBlocks(pinnedCount: Int = 6, tick: Int = 0) -> (SidebarListBlocks, [SidebarSection], SidebarLayoutDocument, [LayoutItemID: SidebarItemInfo]) {
        let topID = SidebarLayoutDocument.topSectionID
        let pinnedID = SidebarLayoutDocument.pinnedSectionID
        let customID = LayoutSectionID("custom-links")
        let homeItem = LayoutItem(id: LayoutItemID("itm-home"), ref: .builtIn(.home))
        let accountItem = LayoutItem(id: LayoutItemID("itm-account"), ref: .builtIn(.account))
        let pinnedItems = (0..<pinnedCount).map { LayoutItem(id: LayoutItemID("itm-pin-\($0)"), ref: .workspace("pin-\($0)")) }
        let customItems = (0..<4).map { LayoutItem(id: LayoutItemID("itm-link-\($0)"), ref: LayoutItemRef(kind: LayoutItemRef.urlKind, value: "https://example.com/\($0)")) }

        let topSection = LayoutSection(id: topID, title: nil, showsTitle: false, region: .top, look: .list, items: [homeItem])
        let pinnedSection = LayoutSection(id: pinnedID, title: "Pinned", showsTitle: true, region: .top, look: .list, items: pinnedItems)
        let customSection = LayoutSection(id: customID, title: "Links", showsTitle: true, region: .top, look: .list, items: customItems)
        let footerSection = LayoutSection(id: SidebarLayoutDocument.bottomSectionID, title: nil, showsTitle: false, region: .bottom, look: .list, items: [accountItem])

        var infos: [LayoutItemID: SidebarItemInfo] = [
            homeItem.id: SidebarItemInfo(title: "Home", symbol: "house"),
            accountItem.id: SidebarItemInfo(title: "Profile", symbol: "person.circle"),
        ]
        for (i, item) in pinnedItems.enumerated() {
            var info = SidebarItemInfo(title: "Pinned \(i)", symbol: "terminal", badge: i == 0 ? tick % 9 : nil)
            info.activity = i == 0 && tick.isMultiple(of: 2) ? .working(progress: nil) : .idle
            info.workspace = WorkspaceID("pin-\(i)")
            infos[item.id] = info
        }
        for (i, item) in customItems.enumerated() {
            infos[item.id] = SidebarItemInfo(title: "Link \(i)", symbol: "globe")
        }

        let blocks = SidebarListBlocks(
            sections: [
                topID.rawValue: topSection,
                pinnedID.rawValue: pinnedSection,
                customID.rawValue: customSection,
            ],
            infos: infos,
            collapsed: [],
            look: .quiet,
            metrics: .bands,
            drawsLines: true,
            appHeights: [:]
        )
        let docSections = [
            SidebarSection(kind: .custom(SidebarCustomSection(id: topID.rawValue, title: nil, showsTitle: false)), nodes: []),
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinnedID.rawValue, title: "Pinned", showsTitle: true)), nodes: []),
            SidebarSection(kind: .custom(SidebarCustomSection(id: customID.rawValue, title: "Links", showsTitle: true)), nodes: []),
        ]
        let doc = SidebarLayoutDocument(revision: 1, sections: [topSection, pinnedSection, customSection, footerSection])
        return (blocks, docSections, doc, infos)
    }

    private static func makeHarness(workspaceCount: Int = 300, withSessionTree: Bool = true, settlesFinished: Bool = true) -> (SidebarView, NSWindow, [WorkspaceID], SidebarListBlocks) {
        _ = NSApplication.shared
        let (blocks, docSections, doc, infos) = makeBlocks()
        let ids = (0..<workspaceCount).map { WorkspaceID("hp-\($0)") }
        let wsNodes = ids.map { id in
            SidebarNode.workspace(SidebarWorkspace(id: id, machineID: .local, title: "Workspace \(id.rawValue)", branch: "main"))
        }
        let sections = docSections + [SidebarSection(kind: .machine(machine), nodes: wsNodes)]
        let model = SidebarModel(sections: sections, activeWorkspaceID: ids.first)
        model.layout = doc
        model.itemInfo = infos
        model.profileAvatar = SidebarAvatar(name: "Leo", color: .blue)
        model.profiles = [SidebarProfile(id: ProfileKey("p0"), name: "Default"), SidebarProfile(id: ProfileKey("p1"), name: "Work")]
        model.settlesFinished = settlesFinished

        if withSessionTree {
            var parents: [WorkspaceID: WorkspaceID] = [:]
            var states: [WorkspaceID: SidebarAgentState] = [:]
            for i in stride(from: 1, to: min(workspaceCount, 120), by: 2) {
                parents[ids[i]] = ids[i - 1]
                states[ids[i]] = .running
            }
            SidebarSessionTree.shared.showsStartedOverride = true
            SidebarSessionTree.shared.state = SidebarSessionTreeState(parents: parents, states: states)
        }

        // The view applies its design's list preferences to the model on every render, so the setting goes there.
        let design = DesignSettings()
        design.sidebarSections.settleFinished = settlesFinished
        let sidebar = SidebarView(model: model, design: design)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 800)
        window.contentView = sidebar
        window.orderFrontRegardless()
        sidebar.list.pointerIsOverList = { _ in false }
        sidebar.list.blocks = blocks
        sidebar.renderNow()
        sidebar.list.reload(animated: false)
        return (sidebar, window, ids, blocks)
    }

    private static func makeWorkspace(_ id: WorkspaceID, title: String? = nil, tick: Int) -> SidebarWorkspace {
        var ws = SidebarWorkspace(id: id, machineID: .local, title: title ?? "Workspace \(id.rawValue)", branch: "main",
                                  unread: tick.isMultiple(of: 3) ? .dot : .none,
                                  activity: tick.isMultiple(of: 2) ? .working(progress: nil) : .idle)
        ws.agentStep = "Step \(tick)"
        return ws
    }

    private static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15
    }

    /// Head-to-head before vs after measurements on the same machine for all 3 hot paths.
    @Test func measureBeforeVsAfterHotPaths() throws {
        let savedState = SidebarSessionTree.shared.state
        let savedOverride = SidebarSessionTree.shared.showsStartedOverride
        defer {
            SidebarSessionTree.shared.state = savedState
            SidebarSessionTree.shared.showsStartedOverride = savedOverride
        }

        let (sidebar, window, ids, blocks) = Self.makeHarness(workspaceCount: 300, withSessionTree: true, settlesFinished: true)
        defer { window.close() }
        let list = sidebar.list
        let model = sidebar.model
        let clock = ContinuousClock()

        // 1. Row patch options: legacy full `list.options(includeGap: true)` vs lightweight `list.patchRowOptions(drawnTree:)`.
        let sampleWS = Self.makeWorkspace(ids[1], tick: 1)
        let sampleSection = try #require(list.sections[model.sections.last!.id])
        let legacyPatchStart = clock.now
        for _ in 0..<200 {
            // Simulates old patchRowsNow: cache-cold settle + parentTitles + full options(includeGap: true) + blockHeights.
            model.settleCache = nil
            model.parentTitlesCache = nil
            _ = SidebarSessionTree.shared.drawn(keeping: model.keptStartedRows)
            let o = list.options(includeGap: true)
            _ = o.rowContent(sampleWS, machine: SidebarLayout.machineLabel(sampleSection, options: o))
            _ = list.metrics.resolved(for: o)
        }
        let legacyPatchMs = Self.ms(legacyPatchStart.duration(to: clock.now))

        let optPatchStart = clock.now
        for tick in 0..<200 {
            let id = ids[tick % 20]
            #expect(model.patchWorkspaces([Self.makeWorkspace(id, tick: tick)]))
        }
        let optPatchMs = Self.ms(optPatchStart.duration(to: clock.now))

        // 2. RenderState build + compare (500 switches): legacy array/string allocations + deep doc/dict compares vs optimized RenderState.
        let design = DesignSettings()
        let legacyRenderStart = clock.now
        var prevLegacy: ([String], [CGFloat], [CGFloat], [String], SidebarLayoutDocument, [LayoutItemID: SidebarItemInfo], [SidebarProfile], Set<WorkspaceID>)?
        for i in 0..<500 {
            let target = ids[i % 15]
            let rowTuning = SidebarRowTuning.all.map { d in TunableStore.shared.override(d.key).map { "\($0)" } ?? "" }
            let titlebarRow = [SidebarStyle.toolbarButtonSize, SidebarStyle.titlebarPlusTrailingInset, TitlebarBandButton.side,
                               Metrics.trafficLightInset, Metrics.space1, Metrics.space2, Metrics.space3]
            let switcherTokens = [Metrics.roomDotSlot, Metrics.roomDotDiameter, Metrics.smallIconSize,
                                  DesignSettings.shared.overrides[.spaceButtonSpacing] ?? 0]
            let topRow = [TopRowLineLook.tunable.value.rawValue, "\(DesignSettings.shared.titlebar)", "\(DesignSettings.shared.tabBarPosition)",
                          "\(Metrics.mainPaneGutter)", "\(Metrics.panePadding)", "\(Metrics.floatingPanes)", "\(Metrics.tabStripHeight)",
                          "\(Metrics.tabHeight)"]
            let drawn = SidebarSessionTree.shared.drawn(keeping: [target])
            var infos = model.itemInfo
            if let avatar = model.profileAvatar {
                for section in model.layout.sections {
                    for item in section.items where item.ref == .builtIn(.account) {
                        var info = infos[item.id] ?? SidebarBuiltIn.account.defaultInfo
                        info.avatar = avatar
                        info.title = avatar.name
                        infos[item.id] = info
                    }
                }
            }
            let cur = (rowTuning, titlebarRow, switcherTokens, topRow, model.layout, infos, model.profiles, drawn?.keeps ?? [])
            if let p = prevLegacy {
                _ = (p.0 == cur.0 && p.1 == cur.1 && p.2 == cur.2 && p.3 == cur.3 && p.4 == cur.4 && p.5 == cur.5 && p.6 == cur.6 && p.7 == cur.7)
            }
            prevLegacy = cur
        }
        let legacyRenderMs = Self.ms(legacyRenderStart.duration(to: clock.now))

        let optRenderStart = clock.now
        var prevOpt: SidebarView.RenderState?
        for i in 0..<500 {
            let target = ids[i % 15]
            model.selectedItem = .workspace(target)
            model.selection = [target]
            let cur = SidebarView.RenderState(model, design)
            _ = (prevOpt == cur)
            prevOpt = cur
        }
        let optRenderMs = Self.ms(optRenderStart.duration(to: clock.now))

        // Full end-to-end renderNow across 500 workspace switches.
        let switchEndToEndStart = clock.now
        for i in 0..<500 {
            let target = ids[i % 15]
            model.selectedItem = .workspace(target)
            model.selection = [target]
            sidebar.renderNow()
        }
        let switchEndToEndMs = Self.ms(switchEndToEndStart.duration(to: clock.now))

        // 3. Block layout evaluation (200 pinned ticks while hovered): legacy per-block double passes vs single-pass blockLayouts.
        let legacyBlockStart = clock.now
        for _ in 0..<200 {
            for _ in 0..<2 {
                for id in blocks.sections.keys {
                    if let content = list.blockContent(id, includeGap: true) {
                        _ = SidebarRegionView.layout(of: content, width: list.bounds.width)
                    }
                }
            }
        }
        let legacyBlockMs = Self.ms(legacyBlockStart.duration(to: clock.now))

        let optBlockLayoutStart = clock.now
        for _ in 0..<200 {
            _ = list.blockLayouts(includeGap: true)
        }
        let optBlockLayoutMs = Self.ms(optBlockLayoutStart.duration(to: clock.now))

        list.pointerIsOverList = { _ in true }
        let optBlockPatchStart = clock.now
        for tick in 1...200 {
            let (nextBlocks, _, _, _) = Self.makeBlocks(pinnedCount: 6, tick: tick)
            #expect(list.patchBlocks(nextBlocks))
        }
        let optBlockPatchMs = Self.ms(optBlockPatchStart.duration(to: clock.now))

        print(String(format: "PERF_BEFORE_AFTER patch_legacy_ms=%.2f patch_opt_e2e_ms=%.2f render_legacy_ms=%.2f render_opt_ms=%.2f switch_e2e_ms=%.2f block_legacy_ms=%.2f block_opt_ms=%.2f block_patch_e2e_ms=%.2f",
                     legacyPatchMs, optPatchMs, legacyRenderMs, optRenderMs, switchEndToEndMs, legacyBlockMs, optBlockLayoutMs, optBlockPatchMs))
        #expect(optPatchMs < legacyPatchMs, "optimized patchRowsNow (\(optPatchMs)ms) should beat legacy options path (\(legacyPatchMs)ms)")
        #expect(optBlockLayoutMs < legacyBlockMs, "single-pass blockLayouts (\(optBlockLayoutMs)ms) should beat legacy multi-pass (\(legacyBlockMs)ms)")
    }

    /// Proves `patchRowsNow` matches full `SidebarLayout.make(..., options: list.options(includeGap: true))` for
    /// parent-titled subagents, PR badges, keycaps, and keeps `settleCache` + `parentTitlesCache` warm on non-title ticks.
    @Test func rowPatchParityAndCacheWarmth() throws {
        let savedState = SidebarSessionTree.shared.state
        let savedOverride = SidebarSessionTree.shared.showsStartedOverride
        let savedPRs = SidebarSessionTree.shared.pullRequests
        defer {
            SidebarSessionTree.shared.state = savedState
            SidebarSessionTree.shared.showsStartedOverride = savedOverride
            SidebarSessionTree.shared.pullRequests = savedPRs
        }

        let (sidebar, window, ids, _) = Self.makeHarness(workspaceCount: 40, withSessionTree: true, settlesFinished: true)
        defer { window.close() }
        let model = sidebar.model
        let list = sidebar.list

        // Prime settleCache and parentTitlesCache.
        let parents = try #require(SidebarSessionTree.shared.state?.parents)
        #expect(model.settlesFinished, "the harness's setting did not reach the model")
        _ = model.settledChats()
        _ = model.parentTitles(parents)
        #expect(model.settleCache?.revision == model.contentRevision)
        #expect(model.parentTitlesCache?.revision == model.contentRevision)

        // Non-title, non-settling status/step patch keeps both caches warm at the new contentRevision.
        let childID = ids[1]
        let parentID = ids[0]
        #expect(model.patchWorkspaces([Self.makeWorkspace(childID, tick: 3)]))
        #expect(model.settleCache?.revision == model.contentRevision)
        #expect(model.parentTitlesCache?.revision == model.contentRevision)

        // Renaming child to match parent's title produces exact `subagentOf` parity with full layout.
        let parentTitle = "Workspace \(parentID.rawValue)"
        #expect(model.patchWorkspaces([Self.makeWorkspace(childID, title: parentTitle, tick: 4)]))
        #expect(model.parentTitlesCache?.revision != model.contentRevision)

        let patchedChild = try #require(list.displayed.row(for: .workspace(childID)))
        let fullLayout = SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: list.options(includeGap: true))
        let expectedChild = try #require(fullLayout.row(for: .workspace(childID)))
        #expect(patchedChild.content == expectedChild.content)
        #expect(patchedChild.content?.subagentOf == parentTitle)

        // PR badge update via SidebarSessionTree.shared.pullRequests patches in place with exact parity.
        SidebarSessionTree.shared.pullRequests = [parentID: SidebarPullRequestBadge(count: 1, status: .passing)]
        sidebar.renderNow()
        let patchedParent = try #require(list.displayed.row(for: .workspace(parentID)))
        let fullAfterPR = SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: list.options(includeGap: true))
        #expect(patchedParent.content == fullAfterPR.row(for: .workspace(parentID))?.content)
    }

    /// Proves revision-guarded `RenderState`, cached `resolvedItemInfo`, `SidebarSessionTree.keptStarted`, and
    /// `SidebarRowTuning.signature` preserve exact change detection.
    @Test func renderStateRevisionAndCacheParity() throws {
        let savedState = SidebarSessionTree.shared.state
        let savedOverride = SidebarSessionTree.shared.showsStartedOverride
        defer {
            SidebarSessionTree.shared.state = savedState
            SidebarSessionTree.shared.showsStartedOverride = savedOverride
        }

        let (sidebar, window, ids, _) = Self.makeHarness(workspaceCount: 20, withSessionTree: true, settlesFinished: false)
        defer { window.close() }
        let model = sidebar.model

        // `resolvedItemInfo` returns the cached dictionary when unchanged and updates on avatar / itemInfo / layout changes.
        let firstResolved = model.resolvedItemInfo
        #expect(firstResolved[LayoutItemID("itm-account")]?.title == "Leo")
        #expect(model.resolvedItemInfo == firstResolved)

        let revBeforeAvatar = model.modelCaches.itemInfoRevision
        model.profileAvatar = SidebarAvatar(name: "Alex", color: .green)
        #expect(model.modelCaches.itemInfoRevision != revBeforeAvatar)
        #expect(model.resolvedItemInfo[LayoutItemID("itm-account")]?.title == "Alex")
        sidebar.renderNow()
        #expect(sidebar.drawnItemInfo[LayoutItemID("itm-account")]?.title == "Alex")

        let revBeforeInfo = model.modelCaches.itemInfoRevision
        model.itemInfo[LayoutItemID("itm-home")] = SidebarItemInfo(title: "Home Updated", symbol: "house", badge: 3)
        #expect(model.modelCaches.itemInfoRevision != revBeforeInfo)
        sidebar.renderNow()
        #expect(sidebar.drawnItemInfo[LayoutItemID("itm-home")]?.badge == 3)

        // `keptStarted` matches `drawn(keeping:)?.keeps` across showsStarted false and true.
        let selection: Set<WorkspaceID> = [ids[0], ids[1], ids[3]]
        SidebarSessionTree.shared.showsStartedOverride = false
        #expect(SidebarSessionTree.shared.keptStarted(selection) == SidebarSessionTree.shared.drawn(keeping: selection)?.keeps)
        #expect(SidebarSessionTree.shared.keptStarted(selection) == [ids[1], ids[3]])
        SidebarSessionTree.shared.showsStartedOverride = true
        #expect(SidebarSessionTree.shared.keptStarted(selection).isEmpty)
        #expect(SidebarSessionTree.shared.keptStarted(selection) == (SidebarSessionTree.shared.drawn(keeping: selection)?.keeps ?? []))
    }

    /// Proves single-pass `blockLayouts` produces identical heights and frames to per-block `blockContent` + `SidebarRegionView.layout`,
    /// and `patchBlocks` rejects height-changing updates.
    @Test func blockLayoutsAndPatchBlocksParity() throws {
        let (sidebar, window, _, _) = Self.makeHarness(workspaceCount: 20, withSessionTree: false, settlesFinished: false)
        defer { window.close() }
        let list = sidebar.list

        let blocks = try #require(list.blocks)
        let singlePass = list.blockLayouts(includeGap: true)
        #expect(singlePass.count == blocks.sections.count)
        for id in blocks.sections.keys {
            let expectedContent = try #require(list.blockContent(id, includeGap: true))
            let expectedLayout = SidebarRegionView.layout(of: expectedContent, width: list.bounds.width)
            let actual = try #require(singlePass[id])
            #expect(actual.content == expectedContent)
            #expect(actual.layout == expectedLayout)
        }

        // Same-height info update patches in place.
        let (sameHeightBlocks, _, _, _) = Self.makeBlocks(pinnedCount: 6, tick: 3)
        #expect(list.patchBlocks(sameHeightBlocks))

        // Structural/count change (different pinnedCount -> different height) is rejected by patchBlocks.
        let (tallerBlocks, _, _, _) = Self.makeBlocks(pinnedCount: 8, tick: 4)
        #expect(!list.patchBlocks(tallerBlocks))
    }
}
