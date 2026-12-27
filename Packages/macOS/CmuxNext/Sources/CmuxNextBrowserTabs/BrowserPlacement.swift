public import Foundation

/// Where a new browser tab of a pane runs (cx-2cob design, decided
/// 2026-10-09): this Mac for this Mac's panes; the pane's machine for
/// another machine's panes while that machine's browser host is available
/// (a cached check, never a wait on the key press). Classic keeps its machine while the host is probed. Otherwise this Mac's
/// tab, which says so with the This Mac omnibar chip; the chip's menu
/// offers Open on <machine>.
public nonisolated enum BrowserPlacement: Equatable, Sendable {
    case local
    case machine(String)

    public static func resolve(isLocal: Bool, machine: String, hostAvailable: Bool, classic: Bool = false) -> BrowserPlacement {
        isLocal || (!classic && !hostAvailable) ? .local : .machine(machine)
    }

    /// The address a new tab opens: on a machine, its record with `url` as
    /// the first page. A local file or a Chromium internal page is this
    /// Mac's own and stays as it is.
    public func address(for url: URL?) -> URL? {
        guard case let .machine(machine) = self else { return url }
        if let url, !["http", "https"].contains(url.scheme?.lowercased() ?? "") { return url }
        return MachineBrowserRecord(machine: machine, initialURL: url).url
    }
}
