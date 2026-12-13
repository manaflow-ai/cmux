import CmuxNextCompat
import Darwin
import Foundation
import ObjectiveC.runtime

// A booted simulator's accessibility tree, through the private bridge Xcode's
// Accessibility Inspector and idb use: macOS's AccessibilityPlatformTranslation
// turns the simulator's iOS accessibility objects into AppKit-shaped elements
// (`AXPTranslator`), and each question it asks travels to the simulator through
// `-[SimDevice sendAccessibilityRequestAsync:completionQueue:completionHandler:]`.
// Every private call is checked first (ObjCPrivateCalls.swift), so a changed
// macOS or Xcode turns the tree off instead of crashing.

/// A `SimDevice` handed from the main actor (where ``SimulatorKitRuntime`` finds it) to the bridge's queue.
/// CoreSimulator's SimDevice messages its service from any queue (idb's transports rely on it); the handle
/// keeps it alive by its address, a `Sendable` value, until the read lets go of the handle.
final class SimulatorDeviceHandle: Sendable {
    private let address: UInt

    init(device: NSObject) {
        address = UInt(bitPattern: Unmanaged.passRetained(device).toOpaque())
    }

    /// The device (nil only for a zero address, which `passRetained` never gives).
    var device: NSObject? {
        UnsafeRawPointer(bitPattern: address).map { Unmanaged<NSObject>.fromOpaque($0).takeUnretainedValue() }
    }

    deinit {
        if let pointer = UnsafeRawPointer(bitPattern: address) { Unmanaged<NSObject>.fromOpaque(pointer).release() }
    }
}

/// The bridge's translator and the queue every read runs on. ``SimulatorKitHID`` owns the app's one bridge: the
/// translator has one delegate per process, so a second bridge would take it over. `AXPTranslator` is a process-wide
/// singleton that is not thread safe and asks its delegate for each answer synchronously, so reads are
/// serialized on ``work`` and wait there, never on the main thread or the cooperative pool. The translator
/// also needs the main queue to run while it reads (a read made while the main thread waits never finishes),
/// so nothing may block the main thread on a read.
final class SimulatorAccessibilityBridge: Sendable {
    /// The longest one question to the simulator may take; an app that hangs its main thread stops answering.
    static let requestTimeout: DispatchTimeInterval = .seconds(3)

    // concurrency-allow: the translator's single-threaded contract needs one serial queue whose blocking waits stay off the cooperative pool.
    private let work = DispatchQueue(label: "dev.cmux.phone.accessibility", qos: .userInitiated)
    /// The translator, once the first caller loaded it (nil inside: this Mac has none).
    private let loaded = Mutex<Loaded?>(nil)

    private struct Loaded: Sendable {
        let translator: Translator?
    }

    init() {}

    /// Whether the translator is there; the first call maps its framework (a system one, already in the shared cache).
    var isAvailable: Bool { translator != nil }

    private var translator: Translator? {
        loaded.withLock { state in
            if let state { return state.translator }
            let made = Translator.load()
            state = Loaded(translator: made)
            return made
        }
    }

    /// The frontmost app's tree on `device`.
    func tree(_ device: SimulatorDeviceHandle) async throws -> PhoneElement {
        try await run { translator in
            try translator.read(device) { root in SimulatorAXTreeReader().read(root) }
        }
    }

    /// The element at `point` (device points) on `device`, without its children.
    func element(at point: PhonePoint, _ device: SimulatorDeviceHandle) async throws -> PhoneElement? {
        try await run { translator in
            try translator.hit(CGPoint(x: point.x, y: point.y), device) { SimulatorAXTreeReader().single($0) }
        }
    }

    private func run<Value: Sendable>(_ body: @escaping @Sendable (Translator) throws -> Value) async throws -> Value {
        guard let translator else { throw PhoneError.unsupported(mode: .simulator, what: "the accessibility tree") }
        return try await withCheckedThrowingContinuation { continuation in
            work.async {
                translator.install()
                continuation.resume(with: Result { try body(translator) })
            }
        }
    }
}

/// `AXPTranslator` and the delegate that carries its questions to the simulator. Touched only on the
/// bridge's serial queue.
// crash-allow: every use runs on SimulatorAccessibilityBridge's one serial queue.
private final class Translator: @unchecked Sendable {
    let translator: NSObject
    let delegate: SimulatorAXTokenDelegate
    private var installed = false

    private init(translator: NSObject, delegate: SimulatorAXTokenDelegate) {
        self.translator = translator
        self.delegate = delegate
    }

    static func load() -> Translator? {
        let path = "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation"
        // concurrency-allow: maps a system framework once, at the first tree read (the bridge is made lazily).
        guard dlopen(path, RTLD_NOW | RTLD_GLOBAL) != nil,
              let translatorClass = NSClassFromString("AXPTranslator") as? NSObject.Type,
              let meta = object_getClass(translatorClass), class_respondsToSelector(meta, privateSelector("sharedInstance")),
              let shared = translatorClass.perform(privateSelector("sharedInstance"))?.takeUnretainedValue() as? NSObject,
              ["setBridgeTokenDelegate:", "frontmostApplicationWithDisplayId:bridgeDelegateToken:",
               "objectAtPoint:displayId:bridgeDelegateToken:", "macPlatformElementFromTranslation:"]
                .allSatisfy({ shared.responds(to: privateSelector($0)) }),
              let helper = objc_getProtocol("AXPTranslationTokenDelegateHelper")
        else { return nil }
        class_addProtocol(SimulatorAXTokenDelegate.self, helper)
        return Translator(translator: shared, delegate: SimulatorAXTokenDelegate())
    }

    /// Makes the delegate the translator's, at the first read (on the bridge's queue), so checking
    /// ``SimulatorAccessibilityBridge/isAvailable`` turns nothing on.
    func install() {
        guard !installed else { return }
        installed = true
        translator.perform(privateSelector("setBridgeTokenDelegate:"), with: delegate)
        for name in ["setSupportsDelegateTokens:", "setAccessibilityEnabled:"] { privateSetBool(translator, name, true) }
    }

    /// Runs `body` over the frontmost app's element, answering the translator's questions from `device`.
    func read<Value>(_ device: SimulatorDeviceHandle, _ body: (BridgeElement) -> Value) throws -> Value {
        let token = delegate.begin(device)
        defer { delegate.end(token) }
        guard let application = frontmostApplication(token), let root = BridgeElement(application, token: token, in: self) else {
            throw PhoneError.unreadable(what: "the simulator's accessibility tree")
        }
        let value = body(root)
        // A question left unanswered means a tree with holes; say so rather than return it as whole.
        guard !delegate.silent(token) else { throw PhoneError.unreadable(what: "the simulator's accessibility tree") }
        return value
    }

    /// Runs `body` over the element at `point` on `device`; nil when nothing is there.
    func hit<Value>(_ point: CGPoint, _ device: SimulatorDeviceHandle, _ body: (BridgeElement) -> Value) throws -> Value? {
        let token = delegate.begin(device)
        defer { delegate.end(token) }
        let selector = privateSelector("objectAtPoint:displayId:bridgeDelegateToken:")
        typealias Function = @convention(c) (AnyObject, Selector, CGPoint, UInt32, NSString) -> Unmanaged<AnyObject>?
        guard let imp = class_getMethodImplementation(type(of: translator), selector),
              let translation = unsafeBitCast(imp, to: Function.self)(translator, selector, point, 0, token as NSString)?
                .takeUnretainedValue() as? NSObject,
              let element = BridgeElement(translation, token: token, in: self) else {
            if delegate.silent(token) { throw PhoneError.unreadable(what: "the simulator's accessibility tree") }
            return nil
        }
        return body(element)
    }

    private func frontmostApplication(_ token: String) -> NSObject? {
        let selector = privateSelector("frontmostApplicationWithDisplayId:bridgeDelegateToken:")
        typealias Function = @convention(c) (AnyObject, Selector, UInt32, NSString) -> Unmanaged<AnyObject>?
        guard let imp = class_getMethodImplementation(type(of: translator), selector) else { return nil }
        return unsafeBitCast(imp, to: Function.self)(translator, selector, 0, token as NSString)?.takeUnretainedValue() as? NSObject
    }

    /// The AppKit-shaped element for a translation, carrying `token` so its questions reach the right simulator.
    func platformElement(_ translation: NSObject, token: String) -> NSObject? {
        _ = CheckedKVC.set("bridgeDelegateToken", to: token, on: translation)
        return translator.perform(privateSelector("macPlatformElementFromTranslation:"), with: translation)?
            .takeUnretainedValue() as? NSObject
    }
}

/// One `AXPMacPlatformElement`; each value is one question to the simulator.
private struct BridgeElement: SimulatorAXElement {
    let element: NSObject
    let token: String
    let translator: Translator

    init?(_ translation: NSObject, token: String, in translator: Translator) {
        guard let element = translator.platformElement(translation, token: token) else { return nil }
        self.init(element: element, token: token, translator: translator)
    }

    private init(element: NSObject, token: String, translator: Translator) {
        self.element = element
        self.token = token
        self.translator = translator
        // A cached element keeps the token it was made with; point it at this read.
        if let translation = privateObject(element, "translation") { _ = CheckedKVC.set("bridgeDelegateToken", to: token, on: translation) }
    }

    var identity: SimulatorAXIdentity? {
        guard let translation = privateObject(element, "translation"),
              let pid = privateNumber(translation, "pid"), let objectID = privateUInt64(translation, "objectID") else { return nil }
        return SimulatorAXIdentity(pid: Int32(pid), objectID: objectID)
    }

    var role: String? { privateObject(element, "accessibilityRole") as? String }
    var label: String? { privateObject(element, "accessibilityLabel") as? String }
    var value: Any? { attribute("AXValue") }
    var identifier: String? { attribute("AXIdentifier") as? String }

    var frame: CGRect {
        let selector = privateSelector("accessibilityFrame")
        guard element.responds(to: selector), let imp = class_getMethodImplementation(type(of: element), selector) else { return .zero }
        typealias Function = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(imp, to: Function.self)(element, selector)
    }

    var children: [BridgeElement] {
        ((attribute("AXChildren") as? [NSObject]) ?? []).map { BridgeElement(element: $0, token: token, translator: translator) }
    }

    private func attribute(_ name: String) -> Any? {
        let selector = privateSelector("accessibilityAttributeValue:")
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector, with: name)?.takeUnretainedValue()
    }
}

/// `AXPTranslator`'s bridge-token delegate (the `AXPTranslationTokenDelegateHelper` protocol, adopted at
/// load): answers each translator question by sending it to the simulator its token names, and waits.
final class SimulatorAXTokenDelegate: NSObject {
    static let sendSelector = "sendAccessibilityRequestAsync:completionQueue:completionHandler:"

    private struct Read {
        let device: SimulatorDeviceHandle
        var unanswered = 0
    }

    private let reads = Mutex<[String: Read]>([:])
    // concurrency-allow: CoreSimulator delivers each answer on a queue; this one never waits on anything.
    private let replies = DispatchQueue(label: "dev.cmux.phone.accessibility.replies", qos: .userInitiated)

    func begin(_ device: SimulatorDeviceHandle) -> String {
        let token = UUID().uuidString
        reads.withLock { $0[token] = Read(device: device) }
        return token
    }

    func end(_ token: String) {
        reads.withLock { $0[token] = nil }
    }

    /// Whether a question in this read went unanswered.
    func silent(_ token: String) -> Bool {
        reads.withLock { ($0[token]?.unanswered ?? 0) > 0 }
    }

    @objc(accessibilityTranslationDelegateBridgeCallbackWithToken:)
    func bridgeCallback(token: NSString) -> @convention(block) (NSObject?) -> NSObject? {
        let token = token as String
        return { [weak self] request in
            guard let self, let request else { return Self.emptyResponse() }
            guard let device = self.reads.withLock({ $0[token]?.device }) else { return Self.emptyResponse() }
            if let answer = self.send(request, to: device) { return answer }
            self.reads.withLock { $0[token]?.unanswered += 1 }
            return Self.emptyResponse()
        }
    }

    @objc(accessibilityTranslationConvertPlatformFrameToSystem:withToken:)
    func convertPlatformFrame(_ rect: CGRect, token: NSString) -> CGRect {
        // The translator's frames are already in the simulator's screen points, which taps use too.
        rect
    }

    @objc(accessibilityTranslationRootParentWithToken:)
    func rootParent(token: NSString) -> AnyObject? {
        nil
    }

    /// One question to the simulator and its answer; nil when none came in time. Runs on the bridge's queue.
    private func send(_ request: NSObject, to device: SimulatorDeviceHandle) -> NSObject? {
        let selector = privateSelector(Self.sendSelector)
        guard let simDevice = device.device, simDevice.responds(to: selector),
              let imp = class_getMethodImplementation(type(of: simDevice), selector) else { return nil }
        let reply = Reply()
        let done: @convention(block) (NSObject?) -> Void = { answer in reply.deliver(answer) }
        typealias Function = @convention(c) (AnyObject, Selector, AnyObject, DispatchQueue, AnyObject) -> Void
        unsafeBitCast(imp, to: Function.self)(simDevice, selector, request, replies, done as AnyObject)
        // concurrency-allow: bounded by requestTimeout; runs on SimulatorAccessibilityBridge's serial queue, never the main thread.
        return reply.answer(within: SimulatorAccessibilityBridge.requestTimeout)
    }

    private static func emptyResponse() -> NSObject? {
        guard let response = NSClassFromString("AXPTranslatorResponse") as? NSObject.Type,
              let meta = object_getClass(response), class_respondsToSelector(meta, privateSelector("emptyResponse")) else { return nil }
        return response.perform(privateSelector("emptyResponse"))?.takeUnretainedValue() as? NSObject
    }
}

/// One answer handed from CoreSimulator's reply queue to the waiting read.
private final class Reply: Sendable {
    // concurrency-allow: the bounded wait for one answer, on the bridge's own queue (never the main thread).
    private let done = DispatchSemaphore(value: 0)
    /// The answer's address, retained once by ``deliver(_:)`` and released by whoever takes it (or by `deinit`).
    /// An address, not the object, so the lock holds only a `Sendable` value.
    private let answer = Mutex<UInt?>(nil)

    func deliver(_ value: NSObject?) {
        let retained = value.map { UInt(bitPattern: Unmanaged.passRetained($0).toOpaque()) }
        answer.withLock { $0 = retained }
        done.signal()
    }

    func answer(within timeout: DispatchTimeInterval) -> NSObject? {
        // concurrency-allow: bounded by requestTimeout; runs on SimulatorAccessibilityBridge's serial queue.
        guard done.blockingWait(timeout: .now() + timeout) == .success else { return nil }
        let taken: UInt? = answer.withLock { value in
            let current = value
            value = nil
            return current
        }
        guard let taken else { return nil }
        return Self.take(taken)
    }

    deinit {
        // An answer that came after its read stopped waiting.
        if let late = answer.withLock({ $0 }) { _ = Self.take(late) }
    }

    private static func take(_ address: UInt) -> NSObject? {
        guard let pointer = UnsafeRawPointer(bitPattern: address) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue() as? NSObject
    }
}

/// `-[target selector:flag]`, when the object answers it.
private func privateSetBool(_ target: NSObject, _ name: String, _ flag: Bool) {
    let selector = privateSelector(name)
    guard target.responds(to: selector), let imp = class_getMethodImplementation(type(of: target), selector) else { return }
    typealias Function = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(imp, to: Function.self)(target, selector, flag)
}

/// An unsigned 64-bit property read exactly (``privateNumber`` goes through a Double), checked by its encoding.
private func privateUInt64(_ target: NSObject, _ name: String) -> UInt64? {
    let selector = privateSelector(name)
    guard target.responds(to: selector), let method = class_getInstanceMethod(type(of: target), selector) else { return nil }
    let encoded = method_copyReturnType(method)
    defer { free(encoded) }
    guard ["Q", "q"].contains(String(cString: encoded)) else { return nil }
    typealias Function = @convention(c) (AnyObject, Selector) -> UInt64
    return unsafeBitCast(method_getImplementation(method), to: Function.self)(target, selector)
}
