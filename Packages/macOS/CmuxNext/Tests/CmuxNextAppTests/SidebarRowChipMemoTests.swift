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

    /// Options nobody set up, as the model makes them for each reload (`SidebarModel.rowOptions`): one more layout of an
    /// unchanged list asks the chip rule nothing. `CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO=0` in the environment is the way
    /// back: then it asks once per row, as it did before the memo.
    @Test(arguments: [40, 1_500])
    func optionsKeepTheAnswersUnlessTheEnvironmentTurnsThatOff(_ total: Int) {
        let off = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO"] == "0"
        let sections = Self.sections(total)
        let options = SidebarLayoutOptions()
        _ = SidebarLayout.make(sections: sections, metrics: .standard, options: options) // fills the row content cache
        let calls = Self.calls { _ = SidebarLayout.make(sections: sections, metrics: .standard, options: options) }
        print("SIDEBAR-ROW-CHIP-DEFAULT rows=\(total): bridge calls of one more layout with the options as made: \(calls), switched off: \(off)")
        #expect(SidebarLayoutOptions.memoizesRowChips == !off)
        #expect((options.rowChips != nil) == !off)
        #expect(off ? calls >= total : calls == 0, "rows \(total): \(calls) bridge calls, switched off: \(off)")
    }

    /// One row whose chip state changes under one memo, as a row's does between the layouts of one list. After every
    /// change the row draws the chip the rule gives the state it has now: the memo keeps the rule's yes or no per state
    /// name, never a state, so a state that changes under the same name (working since another time) is read from the
    /// row, and a name asked again after others answers as it did.
    @Test func aRowsChipFollowsItsStateUnderOneMemo() {
        var plain = SidebarLayoutOptions(), kept = SidebarLayoutOptions()
        plain.rowChips = nil
        kept.rowChips = RustReplyCache()
        let earlier = Date(timeIntervalSince1970: 1_800_000_000), later = Date(timeIntervalSince1970: 1_800_000_600)
        let walk: [SidebarPriorityEntry.State?] = [.working(since: earlier), .working(since: later), .needsYou, .done, .needsYou, .failed, nil,
                                                   .lost, .ciFailing, .idle, .working(since: nil), .needsYou, nil, .failed, .done]
        // The states that ask for the person (`row_chip` in the reducer): the only ones a row draws a chip for.
        let asking: [SidebarPriorityEntry.State] = [.needsYou, .failed, .lost, .ciFailing]
        var ws = Self.rows(1)[0]
        for (step, state) in walk.enumerated() {
            ws.agentChip = state
            let a = plain.rowContent(ws, machine: nil), b = kept.rowContent(ws, machine: nil)
            let expected: SidebarPriorityEntry.State? = state.flatMap { asking.contains($0) ? $0 : nil }
            #expect(b.chip == expected, "step \(step), state \(String(describing: state)): drew \(String(describing: b.chip))")
            #expect(a == b, "step \(step), state \(String(describing: state))")
        }
        #expect((kept.rowChips?.calls ?? 0) <= 8)
    }
}
