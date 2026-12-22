// DEBUG and Demo builds only: what changed between the Metal Workspaces list's drawn frames, for the list bench.
#if os(iOS) && DEBUG
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import Foundation

/// Under the list bench (`ListApplyProbe.keepsFrameSteps`), each drawn frame is told to the bench's frame steps with
/// what changed since the one before, so a busy frame says why it was drawn: `why.offset`, `why.height`,
/// `why.viewport`, `why.rows` (rows came, went or moved), `why.content` (a row's drawing was made again), `why.time` (only
/// timed pieces), `why.same` (nothing a person sees).
@MainActor
final class WorkspacesMetalFrameWhy {
    private var last: (offset: Double, height: Double, size: CGSize, rows: [String: (CGPoint, Int)])?

    func drawn(_ frame: ListFrame) {
        let probe = ListApplyProbe.shared
        guard probe.keepsFrameSteps else { last = nil; return }
        var rows: [String: (CGPoint, Int)] = [:]
        for row in frame.rows { rows[row.id] = (row.origin, ObjectIdentifier(row.display).hashValue) }
        defer { last = (frame.offset, frame.contentHeight, frame.viewportSize, rows) }
        guard let last else { probe.record("why.first", ms: 1); return }
        var any = false
        func tell(_ name: String, _ changed: Bool) {
            guard changed else { return }
            probe.record(name, ms: 1)
            any = true
        }
        tell("why.offset", last.offset != frame.offset)
        tell("why.height", last.height != frame.contentHeight)
        tell("why.viewport", last.size != frame.viewportSize)
        tell("why.rows", Set(last.rows.keys) != Set(rows.keys) || rows.contains { last.rows[$0.key]?.0 != $0.value.0 })
        tell("why.content", rows.contains { id, value in last.rows[id].map { $0.1 != value.1 } ?? false })
        if !any { probe.record(frame.hasSpinner ? "why.time" : "why.same", ms: 1) }
    }
}
#endif
