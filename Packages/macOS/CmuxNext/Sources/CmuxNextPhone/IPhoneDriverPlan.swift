import Foundation

/// Setting `iphoneUse.driver`: which driver drives a real iPhone when an agent names none (CmuxNextSettings'
/// `IPhoneUseDriver` carries the same raw values; this module does not depend on settings). Bluetooth, the default,
/// is iPhone Use's way; `auto` tries ``IPhoneDriverPlan/autoOrder``; xctest and mirroring are for development.
public enum IPhoneDriverSetting: String, Sendable, Hashable, CaseIterable {
    case bluetooth, auto, xctest, mirroring

    public static let `default`: IPhoneDriverSetting = .bluetooth

    /// The one driver this setting pins, nil for ``auto``.
    public var pinned: IPhoneDriverKind? { IPhoneDriverKind(rawValue: rawValue) }

    public init(_ kind: IPhoneDriverKind?) { self = kind.flatMap { IPhoneDriverSetting(rawValue: $0.rawValue) } ?? .auto }

}

/// Which drivers to try for one call: `cmux-phone-core`'s `iphone_use_driver_order`. An explicit `driver` (an
/// agent's argument, kept per phone by ``IPhoneDriverRegistry/prefer(_:for:)``) wins, then the person's setting,
/// else every driver in order.
public struct IPhoneDriverPlan: Sendable, Hashable {
    public enum Source: String, Sendable, Hashable { case named, setting, auto }
    public let order: [IPhoneDriverKind]
    /// Only `order[0]` may drive the phone: a call that finds it not ready says its setup step.
    public let pinned: Bool
    public let source: Source

    /// The order `auto` tries drivers in (cmux-phone-core `Driver::ORDER`).
    public static let autoOrder: [IPhoneDriverKind] = [.bluetooth, .xctest, .mirroring]

    /// The driver to name for the call (``IPhoneDrivers/driver(for:kind:)``): the pinned one, nil for "first ready".
    public var kind: IPhoneDriverKind? { pinned ? order.first : nil }

    public static func make(named: IPhoneDriverKind?, setting: IPhoneDriverSetting) -> IPhoneDriverPlan {
        var fields: [String: Any] = ["setting": setting.rawValue]
        if let named { fields["driver"] = named.rawValue }
        if let reply = PhoneRules.ask("iphone_use_driver_order", fields),
           let words = reply["order"] as? [String], let pinned = reply["pinned"] as? Bool,
           let source = (reply["source"] as? String).flatMap(Source.init(rawValue:)) {
            let order = words.compactMap(IPhoneDriverKind.init(rawValue:))
            if order.count == words.count, !order.isEmpty { return IPhoneDriverPlan(order: order, pinned: pinned, source: source) }
        }
        return fallback(named: named, setting: setting)
    }

    /// The rules of `iphone_use::driver_plan` for a linked library without them (the app FFI pin lags the Rust).
    static func fallback(named: IPhoneDriverKind?, setting: IPhoneDriverSetting) -> IPhoneDriverPlan {
        if let named { return IPhoneDriverPlan(order: [named], pinned: true, source: .named) }
        if let kind = setting.pinned { return IPhoneDriverPlan(order: [kind], pinned: true, source: .setting) }
        return IPhoneDriverPlan(order: autoOrder, pinned: false, source: .auto)
    }

    /// The driver that drives the phone now, from the last readiness read: the pinned one if it is ready, else
    /// (auto) the first ready one; nil when none is.
    public func active(_ readiness: [IPhoneDriverKind: IPhoneDriverReadiness]) -> IPhoneDriverKind? {
        order.first { readiness[$0] == .ready }.flatMap { pinned && $0 != order.first ? nil : $0 }
    }
}
