public import Foundation

/// How cmux drives a real (physical) iPhone. Xcode's `devicectl` only takes screenshots and video, so input
/// on a real phone comes from one of these drivers. cmux builds each one in house and judges them side by side
/// (plans/cmux-next/iphone-use.md); the phone tab and iPhone Use use whichever is ready, in `preferred` order.
public enum IPhoneDriverKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// A UI-test runner cmux installs on a phone in Developer Mode (XCTest's event synthesis over USB).
    case xctest
    /// The phone's screen over USB as a capture device, and input as a Bluetooth pointer AssistiveTouch follows.
    case bluetooth
    /// The Mac's iPhone Mirroring window: its frames for the screen, pointer and keys for input.
    case mirroring
}

/// Whether a driver can drive one phone now, and what a person must do when it cannot.
public enum IPhoneDriverReadiness: Sendable, Hashable {
    case ready
    /// One setup step stands between the phone and this driver ("Turn on Developer Mode", "Pair over Bluetooth").
    case needsSetup(String)
    /// This driver can never drive the phone on this Mac (why, for the person and the agent).
    case unavailable(String)

    public var isReady: Bool { self == .ready }
}

/// One way to drive real iPhones. Points are device points, top-left origin, as on a simulator.
public protocol IPhoneDeviceDriver: Sendable {
    var kind: IPhoneDriverKind { get }
    func readiness(_ udid: String) async -> IPhoneDriverReadiness
    /// Writes a PNG of the screen to `file`.
    func screenshot(_ udid: String, to file: URL) async throws
    /// The screen in points, current orientation.
    func screenPoints(_ udid: String) async throws -> PhonePoint
    /// Taps, swipes, text and buttons; other inputs throw ``PhoneError/unsupported(mode:what:)``.
    func send(_ input: PhoneInput, to udid: String) async throws
    /// The front app's accessibility tree, frames in points.
    func accessibilityTree(_ udid: String) async throws -> PhoneElement
}

extension IPhoneDeviceDriver {
    public func accessibilityTree(_ udid: String) async throws -> PhoneElement {
        throw PhoneError.unsupported(mode: .device, what: "the accessibility tree (\(kind.rawValue) driver)")
    }
}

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
