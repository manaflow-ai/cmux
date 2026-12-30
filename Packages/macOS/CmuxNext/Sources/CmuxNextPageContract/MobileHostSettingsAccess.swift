/// Settings store seam for `CmuxNextMobileHost` (`mobile.*` toggles and writes),
/// decoupling `CmuxNextMobileHost` from `CmuxNextSettings`.
@MainActor
public protocol MobileHostSettingsAccess: AnyObject {
    var allowIPhoneConnections: Bool { get }
    var startFromPhone: Bool { get }
    var autoApprovePhones: Bool { get }
    var siteDataHandoff: Bool { get }
    var phoneFolderAccess: Bool { get }
    var chatFileRoots: [String] { get }
    func setAllowIPhoneConnections(_ enabled: Bool) async throws
}
