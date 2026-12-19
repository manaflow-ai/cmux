public import AppKit
public import CmuxNextControl
public import CmuxNextSettings
import Foundation

/// `agent.chat.memory` on the app control socket (`cmux app chat memory`, every build): the process ids the
/// CLI needs to read each open agent chat's memory, and nothing else. The App only hands over pids; the CLI
/// (Rust, cmux-tui `cli/app/chat_memory.rs`) reads each process's physical footprint, groups pages that
/// share one WebContent process so it counts once, and works out the ratio against an empty chat's page.
/// Read-only and on request: it never shows, loads or wakes a page, and keeps no timer or sample.
public struct AgentChatMemoryControl: Sendable {
    public nonisolated static let method = "agent.chat.memory"

    /// One open chat page: its machine and tab, the page, and whether it is a New Tab page (a chat with nothing in it).
    public typealias Chat = (machine: String, tab: String, view: AgentPaneView, newTab: Bool)

    /// The app's chat pages.
    let chats: @MainActor @Sendable () -> [Chat]
    /// The local daemon's pid.
    let daemonPid: @MainActor @Sendable () -> Int32?
    /// The Chromium renderer pid behind each given page view (a pane's ``AgentPaneView/focusTarget``),
    /// by the view's `ObjectIdentifier` (the app reads the Chromium helpers once per call). Views it
    /// cannot name are left out.
    let chromiumPids: @MainActor @Sendable ([NSView]) -> [ObjectIdentifier: Int32]

    public init(chats: @escaping @MainActor @Sendable () -> [Chat],
                daemonPid: @escaping @MainActor @Sendable () -> Int32?,
                chromiumPids: @escaping @MainActor @Sendable ([NSView]) -> [ObjectIdentifier: Int32] = { _ in [:] }) {
        self.chats = chats
        self.daemonPid = daemonPid
        self.chromiumPids = chromiumPids
    }

    public var controlMethod: ControlMethod {
        let chats = chats
        let daemonPid = daemonPid
        let chromiumPids = chromiumPids
        return .mainActor(Self.method) { _ in
            let open = chats()
            let unnamed = open.map(\.view).filter { $0.flickerPid <= 0 }.map(\.focusTarget)
            return .value(Self.handover(chats: open, appPid: ProcessInfo.processInfo.processIdentifier, daemonPid: daemonPid(),
                                        chromiumPids: unnamed.isEmpty ? [:] : chromiumPids(unnamed)))
        }
    }

    /// Each chat's process: the WebKit WebContent process, else the Chromium renderer `chromiumPids`
    /// names (before, every Chromium chat read null, so `cmux app perf doctor` listed all of them in
    /// `chats_without_process`). `pid` is null only for a page not loaded yet or ended.
    @MainActor
    static func handover(chats: [Chat], appPid: Int32, daemonPid: Int32?,
                         chromiumPids: [ObjectIdentifier: Int32] = [:]) -> JSONValue {
        let rows: [JSONValue] = chats.sorted { ($0.machine, $0.tab) < ($1.machine, $1.tab) }.map { chat in
            let pid = Self.pid(webKit: chat.view.flickerPid, chromium: chromiumPids[ObjectIdentifier(chat.view.focusTarget)])
            return .object([
                "tab": .string(chat.tab),
                "machine": .string(chat.machine),
                "pid": pid.map { .number(Double($0)) } ?? .null,
                "new_tab": .bool(chat.newTab),
                "frozen": .bool(chat.view.pageIsFrozen),
            ])
        }
        return .object([
            "app_pid": .number(Double(appPid)),
            "daemon_pids": .array((daemonPid.map { $0 > 0 ? [$0] : [] } ?? []).map { .number(Double($0)) }),
            "chats": .array(rows),
        ])
    }

    /// The WebKit WebContent pid when there is one, else the Chromium renderer's; nil when neither is live.
    nonisolated static func pid(webKit: Int32, chromium: Int32?) -> Int32? {
        if webKit > 0 { return webKit }
        if let chromium, chromium > 0 { return chromium }
        return nil
    }
}
