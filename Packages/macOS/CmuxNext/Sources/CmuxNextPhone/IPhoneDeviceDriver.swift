public import Foundation
import CmuxNextCompat

// How a driver joins (one line, no other shared file): `registry.register(MyDriver())` in
// ``IPhoneDriverRegistry/registerBuiltIns()`` below for a driver in this module, or, for a driver that lives
// elsewhere or needs the app's services (one that reaches the Computer Use helper, which holds the system grants),
// in `IPhoneDriverWiring.register` (CmuxNextPhoneActions), which the app runs once at launch on the app's one registry
// (`PhoneService.drivers`); xctest, bluetooth and mirroring register there. The registry keeps the order of
// ``IPhoneDriverKind/allCases`` (the default order: bluetooth first, plans/cmux-next/iphone-use.md), whatever
// order drivers register in; registering a kind again replaces the earlier driver. ``XcodePhoneBackend`` reads
// the registry on every call, so a driver registered after launch is used at once.

/// How cmux drives a real (physical) iPhone. Xcode's `devicectl` only takes screenshots and video, so input
/// on a real phone comes from one of these drivers. cmux builds each one in house and judges them side by side
/// (plans/cmux-next/iphone-use.md); the phone tab and iPhone Use use whichever is ready, in `preferred` order.
public enum IPhoneDriverKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// The phone's screen over USB as a capture device, and input as a Bluetooth pointer AssistiveTouch follows.
    /// iPhone Use's way (the owner, 2026-12-11); the others are for development.
    case bluetooth
    /// A UI-test runner cmux installs on a phone in Developer Mode (XCTest's event synthesis over USB).
    case xctest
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
        throw PhoneError.unsupported(mode: .device, what: steps.isEmpty ? "input" : "input until one driver is set up (\(steps.joined(separator: "; ")); \(IPhoneSetupGuide.agentPointer))")
    }
}

/// The real-phone drivers this app has: each driver adds itself once (see the comment at the top of this file).
/// The app makes one (``PhoneService/drivers``) and hands it to its backend.
public final class IPhoneDriverRegistry: Sendable {
    private struct State {
        var drivers: [IPhoneDriverKind: any IPhoneDeviceDriver] = [:]
        /// The last readiness each driver reported per phone UDID (``refreshReadiness(_:)``), so the synchronous
        /// capability check knows whether a real phone takes input.
        var readiness: [String: [IPhoneDriverKind: IPhoneDriverReadiness]] = [:]
        /// The driver an action last named for a phone (`driver` argument): later calls on that phone use it too.
        var preferred: [String: IPhoneDriverKind] = [:]
        /// The person's `iphoneUse.driver` (the app keeps it current from settings).
        var setting = IPhoneDriverSetting.default
    }

    private let state = Mutex(State())

    public init() {}

    /// Adds `driver`, replacing an earlier one of its kind.
    public func register(_ driver: any IPhoneDeviceDriver) {
        state.withLock { $0.drivers[driver.kind] = driver }
    }

    /// Removes the driver of `kind` (tests; a driver turned off).
    public func unregister(_ kind: IPhoneDriverKind) {
        state.withLock {
            $0.drivers[kind] = nil
            for udid in $0.readiness.keys { $0.readiness[udid]?[kind] = nil }
        }
    }

    /// The registered drivers in the order cmux tries them.
    public var drivers: IPhoneDrivers {
        let all = state.withLock { $0.drivers }
        return IPhoneDrivers(IPhoneDriverKind.allCases.compactMap { all[$0] })
    }

    /// Asks every driver how ready it is for `udid` and keeps the answers (the phone list calls it per real phone).
    @discardableResult
    public func refreshReadiness(_ udid: String) async -> [IPhoneDriverKind: IPhoneDriverReadiness] {
        var answers: [IPhoneDriverKind: IPhoneDriverReadiness] = [:]
        for driver in drivers.all { answers[driver.kind] = await driver.readiness(udid) }
        let known = answers
        state.withLock { $0.readiness[udid] = known }
        return known
    }

    /// The readiness last read for `udid` (empty before the first ``refreshReadiness(_:)``).
    public func lastReadiness(_ udid: String) -> [IPhoneDriverKind: IPhoneDriverReadiness] {
        state.withLock { $0.readiness[udid] ?? [:] }
    }

    /// Whether a driver was ready for `udid` when last asked.
    public func hasReadyDriver(_ udid: String) -> Bool {
        lastReadiness(udid).values.contains(.ready)
    }

    /// Uses `kind` for phone `udid` from now on (an action named it); nil goes back to the first ready driver.
    public func prefer(_ kind: IPhoneDriverKind?, for udid: String) {
        state.withLock { $0.preferred[udid] = kind }
    }

    /// The driver named for `udid`, nil: the first ready one.
    public func preferred(_ udid: String) -> IPhoneDriverKind? {
        state.withLock { $0.preferred[udid] }
    }

    /// The person's `iphoneUse.driver` now; the app sets it at launch and whenever settings change.
    public var setting: IPhoneDriverSetting {
        get { state.withLock { $0.setting } }
        set { state.withLock { $0.setting = newValue } }
    }

    /// The drivers to try for `udid`: the one an action named, else the setting's, else all in order.
    public func plan(_ udid: String) -> IPhoneDriverPlan {
        IPhoneDriverPlan.make(named: preferred(udid), setting: setting)
    }

    /// The driver that drives `udid` now (the plan against the last readiness read), nil when none is ready.
    public func activeDriver(_ udid: String) -> IPhoneDriverKind? {
        plan(udid).active(lastReadiness(udid))
    }

    /// The drivers that ship inside this module, registered once at app launch. A new in-module driver adds one
    /// line here.
    public func registerBuiltIns() {
        // register(XCTestIPhoneDriver())
    }
}
