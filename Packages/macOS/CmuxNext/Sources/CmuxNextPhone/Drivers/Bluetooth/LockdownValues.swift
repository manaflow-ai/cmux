import Darwin
import Foundation

/// Values a wired iPhone reports over lockdown (MobileDevice.framework, private): its Bluetooth address (which
/// Bluetooth peer is this phone) and its device name (which screen capture device is this phone: the capture
/// device's name is the lockdown `DeviceName`, "iPhone (2)" included), and its language (which keyboard layout it reads
/// the Bluetooth keyboard with). Wired, already trusted phones only.
struct LockdownValues: Sendable, Equatable {
    var bluetoothAddress: String
    var deviceName: String
    /// Whether Developer Mode is on (Settings > Privacy & Security > Developer Mode); nil when the phone doesn't say.
    /// Screenshots and app launches over the cable need it.
    var developerMode: Bool?
    /// The phone's language and locale (lockdown `com.apple.international`: "de-DE", "de_DE"); nil when it doesn't say.
    /// The keyboard plans type with the standard hardware keyboard layout of that language (cmux-phone-core
    /// keyboard_layout.rs): iOS reads the Bluetooth keyboard's keys with it, so z on a U.S. layout is y on a German one.
    var language: String?
    var locale: String?

    /// The plan request's fields that pick the keyboard layout (`bluetooth_hid_plan`, `bluetooth_hid_launch_plan`).
    var keyboardFields: [String: Any] {
        var fields: [String: Any] = [:]
        if let language { fields["language"] = language }
        if let locale { fields["locale"] = locale }
        return fields
    }

    typealias Subscribe = @convention(c) (
        @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void, UInt32, UInt32,
        UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    ) -> Int32
    typealias Unsubscribe = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    typealias CopyIdentifier = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFString>?
    private typealias Call = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias CopyValue = @convention(c) (UnsafeMutableRawPointer, CFString?, CFString) -> Unmanaged<CFTypeRef>?

    private static let framework = "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice"

    /// Reads the values of the wired phone `udid`; nil when it is not wired or not trusted, after `timeout`.
    /// Blocking: callers run it off the main thread (the driver calls it from a detached task).
    static func read(udid: String, timeout: TimeInterval = 3) -> LockdownValues? {
        // concurrency-allow: called only from a detached task, never the main thread; MobileDevice is a private
        // framework no host links, so it is opened on first use.
        guard let handle = dlopen(framework, RTLD_LAZY),
              let subscribe = dlsym(handle, "AMDeviceNotificationSubscribe").map({ unsafeBitCast($0, to: Subscribe.self) }),
              let unsubscribe = dlsym(handle, "AMDeviceNotificationUnsubscribe").map({ unsafeBitCast($0, to: Unsubscribe.self) }),
              let identifier = dlsym(handle, "AMDeviceCopyDeviceIdentifier").map({ unsafeBitCast($0, to: CopyIdentifier.self) }),
              let connect = dlsym(handle, "AMDeviceConnect").map({ unsafeBitCast($0, to: Call.self) }),
              let validate = dlsym(handle, "AMDeviceValidatePairing").map({ unsafeBitCast($0, to: Call.self) }),
              let session = dlsym(handle, "AMDeviceStartSession").map({ unsafeBitCast($0, to: Call.self) }),
              let stopSession = dlsym(handle, "AMDeviceStopSession").map({ unsafeBitCast($0, to: Call.self) }),
              let disconnect = dlsym(handle, "AMDeviceDisconnect").map({ unsafeBitCast($0, to: Call.self) }),
              let copyValue = dlsym(handle, "AMDeviceCopyValue").map({ unsafeBitCast($0, to: CopyValue.self) })
        else { return nil }
        let notifications = DeviceNotifications(subscribe: subscribe, unsubscribe: unsubscribe, identifier: identifier)
        return notifications.withDevice(udid: udid, timeout: timeout) { device in
            guard connect(device) == 0 else { return nil }
            defer { _ = disconnect(device) }
            guard validate(device) == 0, session(device) == 0 else { return nil }
            defer { _ = stopSession(device) }
            func string(_ key: String) -> String? { copyValue(device, nil, key as CFString)?.takeRetainedValue() as? String }
            guard let address = string("BluetoothAddress"), let name = string("DeviceName") else { return nil }
            let amfi = copyValue(device, "com.apple.security.mac.amfi" as CFString, "DeveloperModeStatus" as CFString)?.takeRetainedValue()
            let international = "com.apple.international" as CFString
            let language = copyValue(device, international, "Language" as CFString)?.takeRetainedValue() as? String
            let locale = copyValue(device, international, "Locale" as CFString)?.takeRetainedValue() as? String
            return LockdownValues(bluetoothAddress: address.uppercased(), deviceName: name, developerMode: amfi as? Bool,
                                  language: language, locale: locale)
        }
    }
}

/// One MobileDevice device notification, held only while a read uses the phone it found.
///
/// The subscription's context is a box this read owns. MobileDevice keeps calling a subscription until it is
/// unsubscribed: on the next attach, or when a later read runs this thread's run loop. Each read unsubscribes before
/// its box is freed; before that fix (preview24, 2026-12-22) a later callback retained a freed box and the app
/// crashed in `incrementSlow`.
struct DeviceNotifications {
    var subscribe: LockdownValues.Subscribe
    var unsubscribe: LockdownValues.Unsubscribe
    var identifier: LockdownValues.CopyIdentifier

    /// Waits up to `timeout` for the phone `udid`, then runs `body` with it while the subscription (which owns the
    /// device reference) still holds; unsubscribes on every path, then frees the context.
    func withDevice<T>(udid: String, timeout: TimeInterval, _ body: (UnsafeMutableRawPointer) -> T?) -> T? {
        let box = DeviceNotificationBox()
        box.want = udid
        box.identifier = identifier
        let callback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { info, context in
            // struct am_device_notification_callback_info { am_device *dev; unsigned int msg; ... }
            guard let info, let context else { return }
            let box = Unmanaged<DeviceNotificationBox>.fromOpaque(context).takeUnretainedValue()
            let device = info.load(as: UnsafeMutableRawPointer?.self)
            let message = info.load(fromByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
            guard message == 1, let device, let copy = box.identifier,
                  let id = copy(device)?.takeRetainedValue() as String?, id == box.want else { return }
            box.found = device
        }
        var notification: UnsafeMutableRawPointer?
        let context = Unmanaged.passRetained(box).toOpaque()
        // Runs last: the box outlives the subscription.
        defer { Unmanaged<DeviceNotificationBox>.fromOpaque(context).release() }
        guard subscribe(callback, 0, 0, context, &notification) == 0 else { return nil }
        defer { _ = unsubscribe(notification) }
        let deadline = Date().addingTimeInterval(timeout)
        // concurrency-allow: this detached task's own thread runs its run loop to receive MobileDevice's device
        // notification (it is delivered there); bounded by `timeout`, never the main thread.
        while box.found == nil, Date() < deadline {
            // concurrency-allow: see above; the detached task's own run loop, bounded by `timeout`.
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        guard let device = box.found else { return nil }
        return body(device)
    }
}

/// What a ``DeviceNotifications`` callback reads and writes: the phone it waits for and the device it found.
private final class DeviceNotificationBox: @unchecked Sendable { // crash-allow: written by the notification callback on this thread's run loop only
    var want = ""
    var found: UnsafeMutableRawPointer?
    var identifier: LockdownValues.CopyIdentifier?
}
