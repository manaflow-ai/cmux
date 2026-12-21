import CmuxNextCompat

// How a driver joins (one line, no other shared file): `registry.register(MyDriver())` in
// ``IPhoneDriverRegistry/registerBuiltIns()`` below for a driver in this module, or, for a driver that lives
// elsewhere or needs the app's services (one that reaches the Computer Use helper, which holds the system grants),
// in `IPhoneDriverWiring.register` (CmuxNextPhoneActions), which the app runs once at launch on the app's one registry
// (`PhoneService.drivers`); bluetooth registers there. Only ``IPhoneDriverKind/offered`` drivers join the app's
// registry: xctest and mirroring stay compiled but unregistered (``IPhoneDriverRegistry/allowsUnofferedDrivers``,
// on only in tests). The registry keeps the order of
// ``IPhoneDriverKind/allCases`` (the judged default order, plans/cmux-next/iphone-use.md "Judging"), whatever
// order drivers register in; registering a kind again replaces the earlier driver. ``XcodePhoneBackend`` reads
// the registry on every call, so a driver registered after launch is used at once. Which driver a phone uses is the
// person's `iphoneUse.connection` (``IPhoneDriverRegistry/setConnection(_:)``): Cable or Bluetooth when chosen, else
// (Automatic) the first ready one in that order, so Cable only when its helper says the phone is ready.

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
        /// Reads the person's `iphoneUse.connection` (the phone service sets it; Automatic until then).
        var connection: @Sendable () async -> IPhoneConnectionPreference = { .automatic }
    }

    private let state = Mutex(State())

    /// The one switch for drivers cmux does not offer (``IPhoneDriverKind/offered``: xctest, mirroring). Off in
    /// every registry the app makes; only a test (`@testable`, ``init(allowingUnofferedDrivers:)``) turns it on.
    /// Nothing reads it from settings, the environment, MCP or the CLI.
    let allowsUnofferedDrivers: Bool

    public init() { allowsUnofferedDrivers = false }

    /// A registry that also takes the drivers cmux does not offer: tests only.
    init(allowingUnofferedDrivers: Bool) { allowsUnofferedDrivers = allowingUnofferedDrivers }

    /// Whether this registry takes a driver of `kind`.
    func admits(_ kind: IPhoneDriverKind) -> Bool { kind.isOffered || allowsUnofferedDrivers }

    /// Adds `driver`, replacing an earlier one of its kind. A driver cmux does not offer is dropped (returns false).
    @discardableResult
    public func register(_ driver: any IPhoneDeviceDriver) -> Bool {
        guard admits(driver.kind) else { return false }
        state.withLock { $0.drivers[driver.kind] = driver }
        return true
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

    /// Uses `kind` for phone `udid` from now on (an action named it); nil goes back to the first ready driver. A
    /// driver cmux does not offer is ignored.
    public func prefer(_ kind: IPhoneDriverKind?, for udid: String) {
        if let kind, !admits(kind) { return }
        state.withLock { $0.preferred[udid] = kind }
    }

    /// The driver named for `udid`, nil: the first ready one.
    public func preferred(_ udid: String) -> IPhoneDriverKind? {
        state.withLock { $0.preferred[udid] }
    }

    /// How the person's connection setting is read (``PhoneService`` sets it).
    public func setConnection(_ read: @escaping @Sendable () async -> IPhoneConnectionPreference) {
        state.withLock { $0.connection = read }
    }

    /// The driver phone `udid` uses: the one an action named, else the one the connection setting names, else nil
    /// (Automatic: the first ready driver, Cable before Bluetooth).
    public func routed(_ udid: String) async -> IPhoneDriverKind? {
        if let named = preferred(udid) { return named }
        let read = state.withLock { $0.connection }
        return IPhoneDriverKind.named(by: await read())
    }

    /// The drivers that ship inside this module, registered once at app launch. A new in-module driver adds one
    /// line here.
    public func registerBuiltIns() {
        // register(XCTestIPhoneDriver())
    }
}
