import CmuxNextDesign
import Foundation

extension SettingsController {
    /// Enables `sidebar.showSpaces` when no layer (cmux-next.json, MDM, team policy, theme file or
    /// sidebar look) sets it. Uses an atomic `setUnset` write so an explicit `false` written
    /// meanwhile is never overwritten.
    @discardableResult
    public func enableShowSpacesIfUnset() async throws -> Bool {
        let path = SidebarSectionsSetting.showSpacesPath
        let key = path.joined(separator: ".")
        guard !snapshot.sidebarSections.showSpaces,
              managedKeys[key] == nil,
              snapshot.root.value(at: path) == nil else { return false }
        let applied = try await file.setUnset([(path, .bool(true))])
        guard !applied.isEmpty else { return false }
        await reloadAfterWrite()
        return true
    }
}
