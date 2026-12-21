public import CmuxNextDevices
import Foundation

/// A phone this Mac paired (Allow iPhone Connections on) with its Full access switch from Settings > Devices
/// (nil when acpmux's record of it could not be read). SECURITY: an approved phone has the Mac app's rights
/// (cmux-next-ios SECURITY.md, T45, "Screen Sharing from an approved phone"), so its request to see or control this
/// Mac is allowed once at the scope it asked, with nothing stored; every other request, and any doubt about which
/// phone asks, still shows the prompt.
public nonisolated struct MacScreenApprovedPhone: Sendable, Equatable {
    public var name: String
    public var fullAccess: Bool?

    /// What the hub is told: the decision and the session's scope.
    typealias Answer = (decision: SessionDecision, scope: SessionScope)

    /// The viewer as the hub lists it: its platform (nil when unlisted), the access this Mac stored for it (nil: no
    /// row), and how many of the account's hub devices carry its name.
    typealias Viewer = (platform: DevicePlatform?, stored: DeviceScope?, namesakes: Int)

    public init(name: String, fullAccess: Bool?) {
        self.name = name
        self.fullAccess = fullAccess
    }

    /// ``MacScreenApprovalPrompt/pairedPhones``: the approved `phones` (link id and name), each with its Full access
    /// switch read fresh for each request from one `listing` read (`fullAccess` of its id there); a failed read leaves
    /// it unknown (nil), which asks. No phones: nothing is read.
    @MainActor public static func reader<Listing>(phones: @escaping @MainActor () -> [(id: String, name: String)],
                                                  listing: @escaping @MainActor () async -> Listing?,
                                                  fullAccess: @escaping @MainActor (String, Listing) -> Bool?) -> @MainActor () async -> [MacScreenApprovedPhone] {
        {
            let approved = phones()
            guard !approved.isEmpty else { return [] }
            let read = await listing()
            return approved.map { phone in
                MacScreenApprovedPhone(name: phone.name, fullAccess: read.flatMap { fullAccess(phone.id, $0) })
            }
        }
    }

    /// The viewer of `request` among the account's hub `devices`, with the access this Mac stored for it from
    /// `permissions` (this Mac's rows; nil while the hub has not loaded them, which reads as Ask, since a pending
    /// request means the stored access is Ask or View).
    static func viewer(_ request: SessionRequest, devices: [HubDevice], permissions: [HubPermission]?) -> Viewer {
        let stored: DeviceScope? = if let permissions {
            permissions.first { $0.viewerId == request.viewerId }?.scope
        } else {
            .ask
        }
        return (devices.first { $0.id == request.viewerId }?.platform, stored,
                devices.count(where: { $0.name == request.viewerName }))
    }

    /// What the hub is told at once for `request`, or nil: the prompt asks the person. `viewerPlatform` is the
    /// viewer's record on the hub (nil when unlisted), `stored` the access this Mac stored for it (nil: none),
    /// `hubNamesakes` the account's hub devices with the viewer's name. cmux-rd-core's `rd_hub_phone_request`
    /// decides; a refused call asks.
    static func answer(_ request: SessionRequest, viewerPlatform: DevicePlatform?, stored: DeviceScope?,
                       hubNamesakes: Int, phones: [MacScreenApprovedPhone]) -> Answer? {
        var call: [String: Any] = [
            "requested": request.scope.rawValue,
            "viewer_name": request.viewerName,
            "hub_namesakes": hubNamesakes,
            "phones": phones.map { phone -> [String: Any] in
                var row: [String: Any] = ["name": phone.name]
                if let fullAccess = phone.fullAccess { row["full_access"] = fullAccess }
                return row
            },
        ]
        if let viewerPlatform { call["viewer_platform"] = viewerPlatform.rawValue }
        if let stored { call["stored"] = stored.rawValue }
        guard let answer = MacScreenRules.rdHub("rd_hub_phone_request", call)?["answer"] as? [String: Any],
              let decision = (answer["decision"] as? String).flatMap(SessionDecision.init(rawValue:)),
              let scope = (answer["scope"] as? String).flatMap(SessionScope.init(rawValue:)) else { return nil }
        return (decision, scope)
    }
}
