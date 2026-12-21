public import Foundation
import CmuxNextCompat

/// How cmux drives a real (physical) iPhone. Xcode's `devicectl` only takes screenshots and video, so input
/// on a real phone comes from one of these drivers. cmux builds each one in house and judged them side by side
/// (plans/cmux-next/iphone-use.md); the app offers Cable and Bluetooth (``offered``).
public enum IPhoneDriverKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// Touches, buttons and keys through Xcode's CoreDevice (``CableIPhoneDriver``), tried before Bluetooth.
    case cable
    /// A UI-test runner cmux installs on a phone in Developer Mode (XCTest's event synthesis over USB).
    case xctest
    /// The phone's screen over USB as a capture device, and input as a Bluetooth pointer AssistiveTouch follows.
    case bluetooth
    /// The Mac's iPhone Mirroring window: its frames for the screen, pointer and keys for input.
    case mirroring
}

extension IPhoneDriverKind {
    /// The drivers people and agents may use: Cable and Bluetooth (owner decisions, 2026-12-11 and 2026-12-19). The
    /// XCTest runner and iPhone Mirroring are not ready; their code stays, but no agent, MCP tool, CLI run, setting or
    /// environment variable reaches them.
    public static let offered: [IPhoneDriverKind] = [.cable, .bluetooth]

    /// The driver the connection setting names (nil: Automatic, the first ready driver).
    public static func named(by connection: IPhoneConnectionPreference) -> IPhoneDriverKind? {
        switch connection {
        case .automatic: nil
        case .cable: .cable
        case .bluetooth: .bluetooth
        }
    }

    public var isOffered: Bool { Self.offered.contains(self) }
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
