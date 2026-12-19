public import CmuxNextDevices
import Foundation

/// A phone this Mac paired (Allow iPhone Connections on) with its Full access switch from Settings > Devices
/// (nil when acpmux's record of it could not be read). SECURITY: an approved phone has the Mac app's rights
/// (cmux-next-ios SECURITY.md, T45, "Screen Sharing from an approved phone"), so its request to see or control this
/// Mac is answered at once, as the approval prompt's Allow at Full Control; every other request still asks.
public nonisolated struct MacScreenApprovedPhone: Sendable, Equatable {
    public var name: String
    public var fullAccess: Bool?

    /// What the hub is told: the decision, the session's scope, and the access to store afterwards when the
    /// decision alone cannot (a View request: the session stays View, the stored access becomes Full).
    typealias Answer = (decision: SessionDecision, scope: SessionScope, thenPermission: DeviceScope?)

    public init(name: String, fullAccess: Bool?) {
        self.name = name
        self.fullAccess = fullAccess
    }

    /// What the hub is told at once for `request`, or nil: the prompt asks the person. `viewerPlatform` is the
    /// viewer's record on the hub (nil when unlisted), `stored` the access this Mac stored for it (nil: none).
    /// cmux-rd-core's `rd_hub_phone_request` decides; a refused call asks.
    static func answer(_ request: SessionRequest, viewerPlatform: DevicePlatform?, stored: DeviceScope?,
                       phones: [MacScreenApprovedPhone]) -> Answer? {
        var call: [String: Any] = [
            "requested": request.scope.rawValue,
            "viewer_name": request.viewerName,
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
        return (decision, scope, (answer["then_permission"] as? String).flatMap(DeviceScope.init(rawValue:)))
    }
}
