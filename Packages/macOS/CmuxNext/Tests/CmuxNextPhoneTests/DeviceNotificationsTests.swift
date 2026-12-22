import Foundation
import Testing
@testable import CmuxNextPhone

/// A fake MobileDevice notification center: like the real one, it keeps calling every subscription until it is
/// unsubscribed, on attach and whenever the thread's run loop runs.
private enum FakeMobileDevice {
    typealias Callback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    nonisolated(unsafe) static var live: [Int: (callback: Callback, context: UnsafeMutableRawPointer?)] = [:]
    nonisolated(unsafe) static var nextToken = 1
    nonisolated(unsafe) static var attachOnSubscribe = true
    nonisolated(unsafe) static var subscribedDuringBody = false
    nonisolated(unsafe) static let device = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 8)

    static func reset(attach: Bool) {
        live = [:]
        attachOnSubscribe = attach
        subscribedDuringBody = false
    }

    /// Delivers "attached" (message 1) for the phone to every live subscription, as a re-plug does.
    static func attach() {
        let info = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 8)
        defer { info.deallocate() }
        info.storeBytes(of: device, as: UnsafeMutableRawPointer.self)
        info.storeBytes(of: UInt32(1), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for (_, subscription) in live { subscription.callback(info, subscription.context) }
    }

    static let subscribe: LockdownValues.Subscribe = { callback, _, _, context, token in
        let id = FakeMobileDevice.nextToken
        FakeMobileDevice.nextToken += 1
        FakeMobileDevice.live[id] = (callback, context)
        token?.pointee = UnsafeMutableRawPointer(bitPattern: id)
        if FakeMobileDevice.attachOnSubscribe { FakeMobileDevice.attach() }
        return 0
    }
    static let unsubscribe: LockdownValues.Unsubscribe = { token in
        guard let token else { return 1 }
        return FakeMobileDevice.live.removeValue(forKey: Int(bitPattern: token)) == nil ? 1 : 0
    }
    static let identifier: LockdownValues.CopyIdentifier = { _ in Unmanaged.passRetained("UDID" as CFString) }

    static var notifications: DeviceNotifications {
        DeviceNotifications(subscribe: subscribe, unsubscribe: unsubscribe, identifier: identifier)
    }
}

/// preview24 crashed (EXC_BAD_ACCESS in `incrementSlow`, under `LockdownValues.read`'s callback) when MobileDevice
/// called a status read's subscription after that read had freed its context: reads never unsubscribed.
@Suite(.serialized) struct DeviceNotificationsTests {
    @Test func aReadUsesThePhoneWhileSubscribedAndLeavesNoSubscription() {
        FakeMobileDevice.reset(attach: true)
        let value = FakeMobileDevice.notifications.withDevice(udid: "UDID", timeout: 1) { device -> String? in
            FakeMobileDevice.subscribedDuringBody = !FakeMobileDevice.live.isEmpty
            return device == FakeMobileDevice.device ? "found" : nil
        }
        #expect(value == "found")
        #expect(FakeMobileDevice.subscribedDuringBody, "the subscription holds the device while the read uses it")
        #expect(FakeMobileDevice.live.isEmpty)
    }

    @Test func aReadThatFindsNoPhoneLeavesNoSubscription() {
        FakeMobileDevice.reset(attach: false)
        let value = FakeMobileDevice.notifications.withDevice(udid: "UDID", timeout: 0.1) { _ in "found" }
        #expect(value == nil)
        #expect(FakeMobileDevice.live.isEmpty)
    }

    @Test func aReplugAfterManyReadsReachesNoFreedRead() {
        FakeMobileDevice.reset(attach: true)
        for _ in 0..<20 { _ = FakeMobileDevice.notifications.withDevice(udid: "UDID", timeout: 1) { _ in true } }
        FakeMobileDevice.reset(attach: false)
        _ = FakeMobileDevice.notifications.withDevice(udid: "OTHER", timeout: 0.1) { _ in true }
        #expect(FakeMobileDevice.live.isEmpty)
        FakeMobileDevice.attach() // before the fix: 21 freed contexts called here
    }
}
