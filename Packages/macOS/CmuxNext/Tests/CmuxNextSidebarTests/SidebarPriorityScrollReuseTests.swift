import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.closesItsWindows) struct SidebarPriorityScrollReuseTests {
    private static func makeEntries(_ count: Int) -> [SidebarPriorityEntry] {
        let now = Date()
        return (0..<count).map { index in
            let state: SidebarPriorityEntry.State = switch index % 4 {
            case 0: .working(since: now.addingTimeInterval(-Double((index % 10 + 1) * 60)))
            case 1: .needsYou
            case 2: .done
            default: .idle
            }
            return SidebarPriorityEntry(
                id: "chat-\(index)",
                title: "Chat \(index)",
                project: index % 2 == 0 ? "repo-\(index % 5)" : nil,
                machine: index % 3 == 0 ? "remote-\(index % 2)" : nil,
                preview: index % 2 == 0 ? "Latest output line \(index)" : nil,
                state: state,
                unread: index % 3 == 1,
                pinned: index < 2,
                brand: index % 2 == 0 ? "claude" : "openai"
            )
        }
    }

    private static func makePanel(_ entries: [SidebarPriorityEntry], height: CGFloat = 400) -> (SidebarPriorityPanelView, NSWindow) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let panel = SidebarPriorityPanelView(frame: NSRect(x: 0, y: 0, width: 240, height: height))
        window.contentView = panel
        panel.show(SidebarPriorityPanel(entries: entries))
        panel.layoutSubtreeIfNeeded()
        return (panel, window)
    }

    @Test func steadyScrollReusesViewsViaDirectHandoverWithZeroNewAllocations() throws {
        let entries = Self.makeEntries(200)
        let (panel, window) = Self.makePanel(entries)
        defer { window.contentView = nil; window.close() }

        let step = SidebarPriorityRowView.height(hasPreview: false)
        // Warm up past the top overscan so rows enter and leave symmetrically, then on until the view has drawn its most
        // rows at once: rows with a preview are taller, so how many are in view changes from step to step.
        var y: CGFloat = 0
        for _ in 0..<45 {
            y += step
            panel.clip.scroll(to: NSPoint(x: 0, y: y))
        }
        var known = Set(panel.rows.values.map(ObjectIdentifier.init))
        known.formUnion(panel.rowPool.map(ObjectIdentifier.init))

        // Steady scroll down 60 steps and back up 40 steps: reuse every view without allocating new ones.
        for _ in 0..<60 {
            y += step
            panel.clip.scroll(to: NSPoint(x: 0, y: y))
            for row in panel.rows.values {
                #expect(known.contains(ObjectIdentifier(row)), "steady scroll allocated a new SidebarPriorityRowView for \(row.entry.id)")
                #expect(row.superview === panel.document)
                #expect(!row.isHidden && row.alphaValue == 1 && !row.clipsToBounds)
            }
            #expect(panel.rowViewsAlive == panel.rows.count)
        }
        for _ in 0..<40 {
            y -= step
            panel.clip.scroll(to: NSPoint(x: 0, y: y))
            #expect(panel.rowViewsAlive == panel.rows.count)
        }

        // Verify exact row identity and content parity after reuse.
        for index in panel.drawnIndices() {
            let expected = entries[index]
            let row = try #require(panel.rows[expected.id])
            #expect(row.entry == expected)
            #expect(row.slot == panel.slotFrame(index, width: panel.clip.bounds.width))
            #expect(row.frame == row.slot)
        }
    }

    @Test func detachedPoolIsStrictlyBoundedAndReusedAcrossCollapseExpand() {
        let entries = Self.makeEntries(200)
        // Tall viewport so drawn rows exceed `rowPoolLimit` (48).
        let (panel, window) = Self.makePanel(entries, height: 1_200)
        defer { window.contentView = nil; window.close() }
        let drawnBefore = panel.rows.count
        #expect(drawnBefore > SidebarPriorityPanelView.rowPoolLimit)

        // Collapse empties `rows` and recycles into `rowPool`, strictly capped at `rowPoolLimit`.
        panel.show(SidebarPriorityPanel(entries: entries, collapsed: true))
        #expect(panel.rows.isEmpty)
        #expect(panel.rowViewsAlive == 0)
        #expect(panel.rowPool.count == SidebarPriorityPanelView.rowPoolLimit)

        // Re-expanding pops warm views from `rowPool` first.
        let pooledIDs = Set(panel.rowPool.map(ObjectIdentifier.init))
        panel.show(SidebarPriorityPanel(entries: entries, collapsed: false))
        let reused = panel.rows.values.filter { pooledIDs.contains(ObjectIdentifier($0)) }.count
        #expect(reused == SidebarPriorityPanelView.rowPoolLimit)
        #expect(panel.rowPool.isEmpty)
    }

    @Test func formattingAndLazyAccessibilityLabelMatchAcrossReuse() {
        #expect(SidebarPriorityRowView.placeText(machine: nil, project: nil).isEmpty)
        #expect(SidebarPriorityRowView.placeText(machine: "host", project: nil) == "host")
        #expect(SidebarPriorityRowView.placeText(machine: nil, project: "app") == "app")
        #expect(SidebarPriorityRowView.placeText(machine: "host", project: "app") == "host · app")

        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        #expect(SidebarPriorityRowView.elapsed(from: now.addingTimeInterval(-30), to: now) == nil)
        let fiveMin = SidebarPriorityRowView.elapsed(from: now.addingTimeInterval(-300), to: now)
        #expect(fiveMin != nil)
        #expect(SidebarPriorityRowView.elapsed(from: now.addingTimeInterval(-300), to: now) == fiveMin)

        let first = SidebarPriorityEntry(id: "a", title: "Alpha", project: "repo", machine: "box", preview: "hello", state: .needsYou)
        let row = SidebarPriorityRowView(entry: first, now: now)
        #expect(row.accessibilityLabel() == ["Alpha", "box", SidebarPriorityRowView.chipText(.needsYou, now: now), "hello"].joined(separator: ", "))

        row.resetForReuse()
        let second = SidebarPriorityEntry(id: "b", title: "Beta", state: .done)
        row.configure(second, now: now)
        #expect(row.accessibilityLabel() == ["Beta", SidebarPriorityRowView.chipText(.done, now: now)].joined(separator: ", "))
    }
}
