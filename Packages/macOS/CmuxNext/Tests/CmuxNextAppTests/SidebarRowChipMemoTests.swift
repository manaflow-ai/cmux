import CmuxNextCompat
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Every full layout of the sidebar asked Rust the `row_chip` rule once per listed row (1,500 JSON round trips of
/// 17 bytes at 1,500 rows, on the main thread, for a rule with eight possible questions): the row's base content is
/// cached, but the chip is put on after the cache. With `SidebarLayoutOptions.rowChips` the answer per state is asked
/// once and kept by the options of the layout.
@MainActor @Suite(.serialized)
struct SidebarRowChipMemoTests {
    static let states: [SidebarPriorityEntry.State?] = [nil, .needsYou, .done, .failed, .lost, .ciFailing, .working(since: nil),
                                                        .working(since: Date(timeIntervalSince1970: 1_800_000_000)), .idle]

    static func rows(_ total: Int) -> [SidebarWorkspace] {
        (0 ..< total).map { index in
            var ws = SidebarWorkspace(id: WorkspaceID("ws-\(index)"), title: "title \(index)", directory: "~/repo-\(index)", process: "claude",
                                      kind: .harness, kindBrand: "claude")
            ws.agentChip = states[index % states.count]
            return ws
        }
    }

    static func sections(_ total: Int) -> [SidebarSection] {
        [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), isCollapsed: false,
                        nodes: rows(total).map(SidebarNode.workspace))]
    }

    static func calls(_ body: () -> Void) -> Int {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter, operation: body)
        return meter.reading.ops["sidebar.sidebar_row_content"]?.calls ?? 0
    }

    /// The same content for every row and every chip state, with the memo and without it.
    @Test func theMemoDrawsWhatTheRuleAnswers() {
        var plain = SidebarLayoutOptions(), kept = SidebarLayoutOptions()
        plain.rowChips = nil
        kept.rowChips = RustReplyCache()
        for ws in Self.rows(Self.states.count * 3) {
            let a = plain.rowContent(ws, machine: nil), b = kept.rowContent(ws, machine: nil)
            #expect(a == b, "row \(ws.id.rawValue), chip \(String(describing: ws.agentChip))")
            #expect(a.chip == b.chip)
        }
        // Some state shows a chip and some shows none: the comparison above saw both answers.
        let chips = Self.rows(Self.states.count).map { kept.rowContent($0, machine: nil).chip }
        #expect(chips.contains { $0 != nil } && chips.contains { $0 == nil })
        #expect((kept.rowChips?.calls ?? 0) <= 8)
    }

    /// A second layout of an unchanged list: one bridge call per row without the memo, none with it.
    @Test(arguments: [40, 1_500])
    func aLayoutAsksOncePerStateNotPerRow(_ total: Int) {
        let sections = Self.sections(total)
        var plain = SidebarLayoutOptions(), kept = SidebarLayoutOptions()
        plain.rowChips = nil
        kept.rowChips = RustReplyCache()
        var layouts: [[SidebarRow]] = []
        var counts: [Int] = []
        for options in [plain, kept] {
            _ = SidebarLayout.make(sections: sections, metrics: .standard, options: options) // fills the row content cache
            counts.append(Self.calls { layouts.append(SidebarLayout.make(sections: sections, metrics: .standard, options: options).rows) })
        }
        print("SIDEBAR-ROW-CHIP rows=\(total): bridge calls of one more layout: without the memo \(counts[0]), with it \(counts[1])")
        #expect(counts[0] >= total)
        #expect(counts[1] == 0)
        #expect(layouts[0] == layouts[1])
        // The first layout with the memo asked once per state name at most.
        #expect((kept.rowChips?.calls ?? 0) <= 8)
    }

    /// Off unless the app's environment turns it on.
    @Test func theSwitchIsOffByDefault() {
        #expect(SidebarLayoutOptions.memoizesRowChips == (ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO"] == "1"))
        #expect((SidebarLayoutOptions().rowChips != nil) == SidebarLayoutOptions.memoizesRowChips)
    }
}
