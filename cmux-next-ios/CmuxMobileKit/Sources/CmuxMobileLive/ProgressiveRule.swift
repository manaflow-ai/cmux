import Foundation
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

/// The progressive list's rule (Rust: cmux-mobile-link-ffi `progressive_list.rs`), as the projection
/// asks it. Swift only binds: which event applies now, which waits for its row's page and which is
/// dropped is decided there, and so is what each row of a page does. On a platform built without the
/// FFI (the kit's macOS and Linux targets) there is no rule, and a long list is read as before.
struct ProgressiveRule: @unchecked Sendable {
    enum Event { case whole(inRange: Bool), closed, nested }
    enum Action { case apply, keep, drop }
    struct PageRow {
        var take: Bool
        var base: UInt64?
        var replay: [UInt64]
    }

    #if canImport(CmuxMobileLinkFFI)
    private let rule: ProgressiveList

    static func make() -> ProgressiveRule? { ProgressiveRule(rule: ProgressiveList()) }

    func event(_ workspace: Int, _ event: Event, token: UInt64) -> (action: Action, freed: [UInt64]) {
        let kind: ProgressiveEvent = switch event {
        case .whole(let inRange): .whole(inRange: inRange)
        case .closed: .closed
        case .nested: .nested
        }
        let verdict = rule.event(workspace: UInt64(max(workspace, 0)), event: kind, token: token)
        let action: Action = switch verdict.action {
        case .apply: .apply
        case .keep: .keep
        case .drop: .drop
        }
        return (action, verdict.freed)
    }

    func page(_ workspaces: [Int]) -> [PageRow] {
        rule.page(workspaces: workspaces.map { UInt64(max($0, 0)) }).map { PageRow(take: $0.take, base: $0.base, replay: $0.replay) }
    }

    /// The rows kept whole for a place past the pages read, each with what to replay over it.
    func promoteAll() -> [(workspace: Int, row: PageRow)] {
        rule.promote(workspaces: rule.bases()).map { (Int($0.workspace), PageRow(take: $0.take, base: $0.base, replay: $0.replay)) }
    }

    var summary: String {
        let stats = rule.stats()
        return "held=\(stats.held) closed=\(stats.closed) kept=\(stats.kept) tainted=\(stats.tainted) applied=\(stats.applied) deferred=\(stats.deferred) dropped=\(stats.dropped)"
    }
    #else
    static func make() -> ProgressiveRule? { nil }
    func event(_ workspace: Int, _ event: Event, token: UInt64) -> (action: Action, freed: [UInt64]) { (.apply, []) }
    func page(_ workspaces: [Int]) -> [PageRow] { workspaces.map { _ in PageRow(take: true, base: nil, replay: []) } }
    func promoteAll() -> [(workspace: Int, row: PageRow)] { [] }
    var summary: String { "" }
    #endif
}
