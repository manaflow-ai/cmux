// SPDX-License-Identifier: GPL-3.0-or-later
import CoreBluetooth
import Darwin
import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.remote", category: "iphone-bluetooth")

/// The Mac as a classic Bluetooth HID device (keyboard and pointer) through CoreBluetooth's private
/// `CBClassicManager`: it publishes the HID service record (from `cmux-phone-core`, in bluetoothd's own record form),
/// connects to a paired iPhone and opens the HID control (PSM 0x11) and interrupt (PSM 0x13) channels at once (the
/// phone drops an ACL link that opens no profile within about a second), and writes input reports to the interrupt
/// channel. Each phone has its own link, by Bluetooth address: with two phones linked, a write reaches the phone it
/// names, and one phone's link never counts as another's. Every paired phone is listened for from the start, so a
/// phone that connects on its own (the person taps this Mac under the phone's Bluetooth devices) gets its channels
/// instead of having them closed (2026-12-15: only the phone the helper dialed was known; a tap from the other phone
/// showed "Pairing Unsuccessful"). iOS takes it as a Bluetooth keyboard and pointer; with AssistiveTouch on, the pointer drives the touch
/// screen. `CBPeripheralManager` refuses the HID-over-GATT service (0x1812: "The specified UUID is not allowed"),
/// which is why this uses the classic profile.
///
/// Runs in the Computer Use worker so the Bluetooth grant is cmux Remote's, asked once in the existing setup
/// (plans/cmux-next/iphone-use.md); the app's `bluetooth` driver reaches it through ``IPhoneBluetooth``.
/// CoreBluetooth calls back on `queue`; every member is touched there.
final class ClassicHIDDevice: NSObject, @unchecked Sendable { // crash-allow: every member is touched on `queue` only
    enum Failure: Error, Equatable {
        /// CoreBluetooth has no classic manager (an OS without the private API), or Bluetooth is off.
        case unavailable
        /// This process may not use Bluetooth (the person has not allowed it yet, or turned it off).
        case unauthorized
        /// bluetoothd refused the HID record.
        case recordRefused
        /// No HID channel to a phone is open.
        case notConnected
        case writeFailed(Int32)
    }

    /// A phone's HID link state, for readiness.
    struct Peer: Sendable, Equatable {
        var address: String
        var name: String
        var connected: Bool
    }

    /// One phone's HID link: its peer and the channels open to it.
    private final class Link {
        let peer: NSObject
        var control: NSObject?
        var interrupt: NSObject?
        var controlSource: DispatchSourceRead?
        init(peer: NSObject) { self.peer = peer }

        func close() {
            controlSource?.cancel()
            controlSource = nil
            control = nil
            interrupt = nil
        }
    }

    let queue: DispatchQueue
    private var manager: NSObject?
    private var serviceHandle: UInt32 = 0
    /// Each phone's link, by its Bluetooth address (``key(_:)``).
    private var links: [String: Link] = [:]
    /// Called on `queue` when the interrupt channel opens or closes.
    var onChange: (@Sendable () -> Void)?

    init(queue: DispatchQueue = DispatchQueue(label: "cmux.iphone.bluetooth", qos: .userInitiated)) {
        self.queue = queue
    }

    /// Opens the manager and publishes `record` (bluetoothd's form). Waits for the manager to power on.
    func start(record: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard let manager = ObjC.make("CBClassicManager", "initWithQueue:options:", queue) else {
                    continuation.resume(throwing: Failure.unavailable)
                    return
                }
                self.manager = manager
                installCallbacks(manager)
                // bluetoothd answers the classic check-in a moment later; the state then reads powered on.
                waitPoweredOn(manager, tries: 40) { [self] state in
                    guard state == .poweredOn else {
                        continuation.resume(throwing: state == .unauthorized ? Failure.unauthorized : Failure.unavailable)
                        return
                    }
                    // The classic manager never runs CBManager's TCC check itself; bluetoothd already did (it
                    // refuses an unapproved session), so the client-side flag only gates the messages.
                    ObjC.setBool(manager, "setTccApproved:", true)
                    ObjC.objectCall(ObjC.object(manager, "sharedPairingAgent"), "setDelegate:", self)
                    let handle = ObjC.uint32(manager, "addServiceWithData:", record as NSData)
                    guard handle != 0 else {
                        continuation.resume(throwing: Failure.recordRefused)
                        return
                    }
                    serviceHandle = handle
                    ObjC.setBool(manager, "setBTConnectable:", true)
                    let listening = listenForPairedPhones(manager)
                    logger.notice("HID record published, handle \(handle, privacy: .public); listening for \(listening, privacy: .public) paired phone(s)")
                    continuation.resume()
                }
            }
        }
    }

    /// Makes the Mac discoverable (setup: the phone pairs from AssistiveTouch's Bluetooth Devices) or not.
    func setDiscoverable(_ on: Bool) {
        queue.async { [self] in
            guard let manager else { return }
            ObjC.setBool(manager, "setBTDiscoverable:", on)
        }
    }

    /// Reconnects to a paired phone by its Bluetooth address and opens the HID channels (HID device-initiated
    /// reconnection; the record says `ReconnectInitiate`).
    func connect(address: String) {
        queue.async { [self] in
            let key = Self.key(address)
            if links[key]?.interrupt != nil { return }
            guard let manager, let peer = links[key]?.peer ?? ObjC.object(manager, "retrievePeerWithAddress:", address as NSString, nil)
            else {
                logger.error("no paired peer \(address, privacy: .public)")
                return
            }
            attach(peer, address: address)
            ObjC.objectCall(manager, "connectPeer:options:", peer, NSDictionary())
        }
    }

    /// Whether `address`'s interrupt channel is open; nil: whether exactly one phone's is (an app from before addressed
    /// writes).
    // concurrency-allow: the callers are the worker's Bluetooth requests, never the main thread; `queue` only runs
    // CoreBluetooth's short callbacks.
    func isConnected(_ address: String?) -> Bool { queue.sync { channel(for: address) != nil } }

    /// Writes one report (HIDP header included) to `address`'s interrupt channel (nil: the one open link, when only one
    /// is open).
    func write(_ report: [UInt8], to address: String?) throws {
        // concurrency-allow: see isConnected.
        try queue.sync {
            guard let interrupt = channel(for: address) else { throw Failure.notConnected }
            let fd = ObjC.int32(interrupt, "socketFD")
            let written = report.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written != report.count { throw Failure.writeFailed(errno) }
        }
    }

    func stop() {
        queue.async { [self] in
            for link in links.values { link.close() }
            links = [:]
            if let manager {
                if serviceHandle != 0 { ObjC.uint32Call(manager, "removeServiceHandle:", serviceHandle) }
                ObjC.setBool(manager, "setBTDiscoverable:", false)
            }
            manager = nil
        }
    }

    /// Knows every paired iPhone before it connects, so a phone that connects on its own (the person taps this Mac
    /// in its Bluetooth settings) has its channels taken instead of closed ("No known channel": 2026-12-15, a peer
    /// CoreBluetooth was never asked about has no address on this side). The list comes from the manager with an
    /// options dictionary (with nil it never reached bluetoothd), else from the pairing agent, as the system's
    /// own Bluetooth settings read it; each phone is then retrieved by address, which bluetoothd answers. Only
    /// iPhones (or peers whose model isn't known): never a paired keyboard or headphones. Returns how many.
    private func listenForPairedPhones(_ manager: NSObject) -> Int {
        var paired = ObjC.array(manager, "retrievePairedPeersWithOptions:", NSDictionary())
        if paired.isEmpty { paired = ObjC.array(ObjC.object(manager, "sharedPairingAgent"), "retrievePairedPeers") }
        var count = 0
        for candidate in paired where Self.mayBePhone(model: ObjC.object(candidate, "appleModelIdentifier") as? NSString as String?) {
            guard let address = Self.address(of: candidate) else { continue }
            let peer = ObjC.object(manager, "retrievePeerWithAddress:", address as NSString, nil) ?? candidate
            attach(peer, address: address)
            count += 1
        }
        return count
    }

    /// Whether a paired device with this Apple model id may be an iPhone: an `iPhone…` id, or none known.
    static func mayBePhone(model: String?) -> Bool {
        guard let model, !model.isEmpty else { return true }
        return model.hasPrefix("iPhone")
    }

    /// `address`'s open interrupt channel; nil `address`: the only open one (none when two are open).
    private func channel(for address: String?) -> NSObject? {
        Self.pick(links.compactMapValues(\.interrupt), for: address)
    }

    /// The open channel a write goes to: `address`'s (any spelling), else the only one open; nil when `address` has
    /// none, or with no address when none or two or more are open (never a guess between two phones).
    static func pick<Channel>(_ open: [String: Channel], for address: String?) -> Channel? {
        if let address { return open[key(address)] }
        return open.count == 1 ? open.first?.value : nil
    }

    /// A link's key: the address upper-cased (lockdown and CoreBluetooth spell it differently).
    static func key(_ address: String) -> String { address.uppercased() }

    private static func address(of peer: NSObject) -> String? {
        (ObjC.object(peer, "addressString") as? NSString).map { $0 as String }.flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: CoreBluetooth callbacks

    private func installCallbacks(_ manager: NSObject) {
        let connected: @convention(block) (NSObject?, NSError?) -> Void = { [weak self] peer, error in
            guard let self, let peer, error == nil else { return }
            logger.info("phone connected \(peer.description, privacy: .private)")
            guard let address = Self.address(of: peer) else {
                logger.error("a phone connected with no address")
                return
            }
            // Only a phone this side dialed or listens for (never another paired device): a phone that connected on its
            // own opens no channel, so open them, as after our own connect.
            guard links[Self.key(address)] != nil else {
                logger.notice("a device that is not a known phone connected; its channels are left alone")
                return
            }
            if attach(peer, address: address).interrupt == nil { openChannels(peer) }
        }
        let disconnected: @convention(block) (NSObject?, NSError?) -> Void = { [weak self] peer, _ in
            guard let self else { return }
            if let peer, let address = Self.address(of: peer) {
                links[Self.key(address)]?.close()
            } else {
                for link in links.values where link.peer === peer { link.close() }
            }
            onChange?()
        }
        ObjC.objectCall(manager, "setConnectCallback:", connected as AnyObject)
        ObjC.objectCall(manager, "setDisconnectCallback:", disconnected as AnyObject)
    }

    /// Opens control, then interrupt (HID profile order).
    private func openChannels(_ peer: NSObject) {
        ObjC.uint16Call(peer, "openL2CAPChannel:", 0x11)
        // concurrency-allow: runs on this link's private Bluetooth queue, never the main thread; the phone accepts the
        // interrupt channel once the control channel is up (the HID profile's order).
        queue.asyncAfter(deadline: .now() + 0.2) { ObjC.uint16Call(peer, "openL2CAPChannel:", 0x13) }
    }

    /// `address`'s link, made for `peer` with its channel callbacks when new (or when CoreBluetooth hands a new peer
    /// object for the same phone).
    @discardableResult
    private func attach(_ peer: NSObject, address: String) -> Link {
        let key = Self.key(address)
        if let link = links[key], link.peer === peer { return link }
        links[key]?.close()
        let link = Link(peer: peer)
        links[key] = link
        let opened: @convention(block) (NSObject?, NSError?) -> Void = { [weak self, weak link] channel, error in
            guard let self, let link, let channel, error == nil else { return }
            let psm = ObjC.uint16(channel, "PSM")
            if psm == 0x11 {
                link.control = channel
                link.controlSource?.cancel()
                link.controlSource = answerControl(channel)
            } else if psm == 0x13 {
                link.interrupt = channel
                onChange?()
            }
        }
        let closed: @convention(block) (NSObject?, NSError?) -> Void = { [weak self, weak link] channel, _ in
            guard let self, let link else { return }
            if channel === link.interrupt { link.interrupt = nil }
            if channel === link.control {
                link.control = nil
                link.controlSource?.cancel()
                link.controlSource = nil
            }
            onChange?()
        }
        ObjC.objectCall(peer, "setConnectL2CAPCallback:", opened as AnyObject)
        ObjC.objectCall(peer, "setDisconnectL2CAPCallback:", closed as AnyObject)
        return link
    }

    /// The control channel's HIDP transactions: SET_PROTOCOL, SET_IDLE, SET_REPORT get a successful handshake,
    /// GET_REPORT an empty report of the asked id, HID_CONTROL (suspend, exit suspend, unplug) nothing.
    private func answerControl(_ channel: NSObject) -> DispatchSourceRead {
        let fd = ObjC.int32(channel, "socketFD")
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 512)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0, let header = buffer.first else {
                source.cancel()
                return
            }
            let reply = HIDPControl.reply(header: header, reportID: count > 1 ? buffer[1] : nil)
            if !reply.isEmpty { _ = reply.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } }
        }
        source.resume()
        return source
    }

    private func waitPoweredOn(_ manager: NSObject, tries: Int, _ done: @escaping (CBManagerState) -> Void) {
        let state = (manager as? CBManager)?.state ?? .unknown
        if state == .poweredOn || tries <= 0 || state == .unsupported || state == .unauthorized { return done(state) }
        // concurrency-allow: runs on this link's private Bluetooth queue, never the main thread; bluetoothd reports
        // the classic manager powered on a moment after check-in, and the retries are bounded by `tries`.
        queue.asyncAfter(deadline: .now() + 0.1) { [self] in waitPoweredOn(manager, tries: tries - 1, done) }
    }

    // MARK: pairing agent (CBPairingAgentDelegate)

    @objc(pairingAgent:peerDidRequestPairing:type:passkey:)
    func pairingAgent(_ agent: NSObject, peerDidRequestPairing peer: NSObject, type: Int, passkey: NSNumber?) {
        // Numeric comparison: the phone shows the same code and asks its person; the Mac side accepts.
        ObjC.respondToPairing(agent, peer: peer, type: type)
    }

    @objc(pairingAgent:peerDidCompletePairing:)
    func pairingAgent(_ agent: NSObject, peerDidCompletePairing peer: NSObject) {
        logger.info("paired \(peer.description, privacy: .private)")
    }

    @objc(pairingAgent:peerDidFailToCompletePairing:error:)
    func pairingAgent(_ agent: NSObject, peerDidFailToCompletePairing peer: NSObject, error: NSError?) {
        logger.error("pairing failed \(String(describing: error), privacy: .public)")
    }
}

/// HIDP control channel answers (Bluetooth HID profile, section 3.1).
enum HIDPControl {
    static func reply(header: UInt8, reportID: UInt8?) -> [UInt8] {
        switch header >> 4 {
        case 0x1: [] // HID_CONTROL
        case 0x4: // GET_REPORT: DATA | INPUT with the id and a zero body of that report's size
            [0xA1, reportID ?? 1] + [UInt8](repeating: 0, count: bodySize(reportID ?? 1))
        default: [0x00] // HANDSHAKE: successful
        }
    }

    /// The body size of each report in the map (`cmux-phone-core` bluetooth_hid::REPORT_MAP): keyboard 8, pointer
    /// 8 (32 button bits, X, Y), consumer 2.
    static func bodySize(_ id: UInt8) -> Int {
        switch id {
        case 1, 2: 8
        default: 2
        }
    }
}

/// Typed `objc_msgSend` calls for the private CoreBluetooth classes.
enum ObjC {
    /// The one place a selector is named by string: the classes are private, so their headers are not in the SDK.
    /// Every call checks `responds(to:)` first and does nothing when the method is missing.
    private static func selector(_ name: String) -> Selector {
        NSSelectorFromString(name) // crash-allow: callers check responds(to:) before sending it
    }

    private static func imp(_ object: NSObject, _ name: String) -> (Selector, IMP)? {
        let named = selector(name)
        guard object.responds(to: named) else { return nil }
        return (named, object.method(for: named))
    }

    static func object(_ target: NSObject?, _ name: String, _ a: AnyObject? = nil, _ b: AnyObject? = nil) -> NSObject? {
        guard let target, let (sel, fn) = imp(target, name) else { return nil }
        typealias Fn = @convention(c) (NSObject, Selector, AnyObject?, AnyObject?) -> Unmanaged<NSObject>?
        return unsafeBitCast(fn, to: Fn.self)(target, sel, a, b)?.takeUnretainedValue()
    }

    /// An NSArray-returning call (`retrievePairedPeersWithOptions:` with its options, `retrievePairedPeers`), as its
    /// objects.
    static func array(_ target: NSObject?, _ name: String, _ argument: AnyObject? = nil) -> [NSObject] {
        (object(target, name, argument) as? NSArray)?.compactMap { $0 as? NSObject } ?? []
    }

    static func objectCall(_ target: NSObject?, _ name: String, _ a: AnyObject?, _ b: AnyObject? = nil) {
        guard let target, let (sel, fn) = imp(target, name) else { return }
        typealias Fn = @convention(c) (NSObject, Selector, AnyObject?, AnyObject?) -> Void
        unsafeBitCast(fn, to: Fn.self)(target, sel, a, b)
    }

    /// `[[name alloc] init…:first options:nil]`, with the init family's ownership: init consumes the allocated
    /// object and returns a retained one.
    static func make(_ name: String, _ initializer: String, _ first: AnyObject) -> NSObject? {
        guard let type = NSClassFromString(name) as AnyObject?,
              type.responds(to: selector("alloc")),
              let allocated = type.perform(selector("alloc"))?.takeRetainedValue() as? NSObject
        else { return nil }
        let initialize = selector(initializer)
        guard allocated.responds(to: initialize) else { return nil }
        _ = Unmanaged.passRetained(allocated) // the reference init consumes
        return allocated.perform(initialize, with: first, with: nil)?.takeRetainedValue() as? NSObject
    }

    static func setBool(_ target: NSObject, _ name: String, _ value: Bool) {
        guard let (sel, fn) = imp(target, name) else { return }
        typealias Fn = @convention(c) (NSObject, Selector, ObjCBool) -> Void
        unsafeBitCast(fn, to: Fn.self)(target, sel, ObjCBool(value))
    }

    static func uint32(_ target: NSObject, _ name: String, _ argument: AnyObject) -> UInt32 {
        guard let (sel, fn) = imp(target, name) else { return 0 }
        typealias Fn = @convention(c) (NSObject, Selector, AnyObject) -> UInt32
        return unsafeBitCast(fn, to: Fn.self)(target, sel, argument)
    }

    static func uint32Call(_ target: NSObject, _ name: String, _ value: UInt32) {
        guard let (sel, fn) = imp(target, name) else { return }
        typealias Fn = @convention(c) (NSObject, Selector, UInt32) -> Void
        unsafeBitCast(fn, to: Fn.self)(target, sel, value)
    }

    static func uint16Call(_ target: NSObject, _ name: String, _ value: UInt16) {
        guard let (sel, fn) = imp(target, name) else { return }
        typealias Fn = @convention(c) (NSObject, Selector, UInt16) -> Void
        unsafeBitCast(fn, to: Fn.self)(target, sel, value)
    }

    static func int32(_ target: NSObject, _ name: String) -> Int32 {
        guard let (sel, fn) = imp(target, name) else { return -1 }
        typealias Fn = @convention(c) (NSObject, Selector) -> Int32
        return unsafeBitCast(fn, to: Fn.self)(target, sel)
    }

    static func uint16(_ target: NSObject, _ name: String) -> UInt16 {
        guard let (sel, fn) = imp(target, name) else { return 0 }
        typealias Fn = @convention(c) (NSObject, Selector) -> UInt16
        return unsafeBitCast(fn, to: Fn.self)(target, sel)
    }

    /// `-[CBPairingAgent respondToPairingRequest:type:accept:data:]`.
    static func respondToPairing(_ agent: NSObject, peer: NSObject, type: Int) {
        guard let (sel, fn) = imp(agent, "respondToPairingRequest:type:accept:data:") else { return }
        typealias Fn = @convention(c) (NSObject, Selector, NSObject, Int, ObjCBool, AnyObject?) -> Void
        unsafeBitCast(fn, to: Fn.self)(agent, sel, peer, type, ObjCBool(true), nil)
    }
}
