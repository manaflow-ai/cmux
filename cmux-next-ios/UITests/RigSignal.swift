import XCTest

/// Asks the list rig to change what its Mac sends, now (`ListStressRig.listenForSignals`, with
/// `CMUX_MOBILE_LIST_SIGNALS=1`): a Darwin notification `dev.cmux.mobile.rig.<name>`, since the
/// test runs in its own process.
enum RigSignal {
    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("dev.cmux.mobile.rig.\(name)" as CFString), nil, nil, true)
    }
}
