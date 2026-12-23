import CmuxNextCompat
import Foundation
import ObjectiveC.runtime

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
