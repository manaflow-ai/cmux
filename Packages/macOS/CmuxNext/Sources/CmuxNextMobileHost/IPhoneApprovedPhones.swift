import CmuxNextMobile

/// The phones this Mac approved, as Screen Sharing reads them for a request (cmux-next-ios SECURITY.md,
/// "Screen Sharing from an approved phone"): each phone paired here over hostd, by its link id (the id its
/// acpmux record, and so its Full access switch, is named for) and its name. None while Allow iPhone
/// Connections is off.
@MainActor
public struct IPhoneApprovedPhones {
    public init() {}
    public static func list(_ host: IPhoneHostService) -> [(id: String, name: String)] {
        guard host.allowed else { return [] }
        return (host.paired?.hostdDevices ?? []).filter { $0.kind == "phone" }.map { ($0.id, $0.name) }
    }
}
