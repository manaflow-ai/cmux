import Foundation

extension SidebarDocRecords {
    /// Decodes a `sidebar.get` JSON reply off the main actor so large sidebar documents never stall main.
    @concurrent
    static func decodeDocument(_ data: Data) async -> SidebarDocRecords? {
        try? SidebarDocRecords(document: data)
    }
}
