/// The drivers this Mac has, in the order cmux tries them.
public struct IPhoneDrivers: Sendable {
    public let all: [any IPhoneDeviceDriver]
    public init(_ all: [any IPhoneDeviceDriver]) { self.all = all }
    public static let none = IPhoneDrivers([])

    /// The driver of `kind`, or the first ready one when `kind` is nil.
    public func driver(for udid: String, kind: IPhoneDriverKind? = nil) async throws -> any IPhoneDeviceDriver {
        if let kind {
            guard let driver = all.first(where: { $0.kind == kind }) else {
                throw PhoneError.unsupported(mode: .device, what: "the \(kind.rawValue) driver")
            }
            if case .ready = await driver.readiness(udid) { return driver }
            throw PhoneError.driverNotReady(kind: kind, why: await driver.readiness(udid))
        }
        var steps: [String] = []
        for driver in all {
            switch await driver.readiness(udid) {
            case .ready: return driver
            case .needsSetup(let step): steps.append("\(driver.kind.rawValue): \(step)")
            case .unavailable: continue
            }
        }
        throw PhoneError.unsupported(mode: .device, what: steps.isEmpty ? "input" : "input until one driver is set up (\(steps.joined(separator: "; ")))")
    }
}
