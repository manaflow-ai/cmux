import Foundation
public import CmuxNextAgentActivity
public import CmuxNextSidebar

/// The per-window machine surfaces above the durable sidebar document: the Hosts section, which owns
/// its Labs gate. (Agent chats running on other machines came from acpmux peers; that section is gone.)
@MainActor
public final class SidebarMachineSections {
    public let hosts: HostsSidebar

    public init(hosts: HostsSidebar = HostsSidebar()) {
        self.hosts = hosts
    }

    public func bind(host: HostsSidebar.Host, visible: @escaping @MainActor () -> Bool) {
        hosts.bind(host: host, visible: visible)
    }

    public func stop() {
        hosts.stop()
    }

    public func topItems() -> [SidebarTransientItem] {
        let rows = hosts.rows()
        guard hosts.isEnabled else { return [] }
        return rows
    }

    public func activate(_ id: LayoutItemID) -> Bool {
        guard hosts.isEnabled else { return false }
        return hosts.activate(id)
    }
}
