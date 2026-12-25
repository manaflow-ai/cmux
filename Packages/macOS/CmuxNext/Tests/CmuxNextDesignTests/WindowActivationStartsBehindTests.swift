@testable import CmuxNextDesign
import Testing

/// The startup of an update relaunch nobody clicked: windows come in without the keys, so the
/// app the user is in keeps the keyboard; a launch without it keeps its plans.
@Suite struct WindowActivationStartsBehindTests {
    @Test func presentedAndRaisedWindowsComeInWithoutTheKeys() {
        for intent: WindowActivation.Intent in [.present, .raise] {
            #expect(WindowActivation.plan(intent, noActivate: false, testScreen: false, startsBehind: true)
                == .init(order: .orderFront, activatesApp: false))
            #expect(WindowActivation.plan(intent, noActivate: false, testScreen: false)
                == .init(order: .makeKeyAndOrderFront, activatesApp: false))
        }
    }

    @Test func aUsersFocusAndNoActivateLaunchesKeepTheirPlans() {
        #expect(WindowActivation.plan(.focus, noActivate: false, testScreen: false, startsBehind: true)
            == .init(order: .makeKeyAndOrderFront, activatesApp: true))
        #expect(WindowActivation.plan(.present, noActivate: true, testScreen: false, startsBehind: true)
            == WindowActivation.plan(.present, noActivate: true, testScreen: false))
    }

    @Test func foregroundUpdateRelaunchActivatesOnPresentAndRaiseButNeverUnderNoActivateOrStayBehind() {
        for intent: WindowActivation.Intent in [.present, .raise] {
            #expect(WindowActivation.plan(intent, noActivate: false, testScreen: false, startsBehind: false, relaunchToFront: true)
                == .init(order: .makeKeyAndOrderFront, activatesApp: true))
            #expect(WindowActivation.plan(intent, noActivate: true, testScreen: false, startsBehind: false, relaunchToFront: true)
                == WindowActivation.plan(intent, noActivate: true, testScreen: false))
            #expect(WindowActivation.plan(intent, noActivate: false, testScreen: false, startsBehind: true, relaunchToFront: true)
                == .init(order: .orderFront, activatesApp: false))
        }
        #expect(WindowActivation.plan(.presentBehind, noActivate: false, testScreen: false, startsBehind: false, relaunchToFront: true)
            == .init(order: .orderBack, activatesApp: false))
    }
}

extension WindowActivationStartsBehindTests {
    @Test func dockReopenOrdersWithoutBlockingMakeKeyRestore() {
        #expect(WindowActivation.plan(.reopen, noActivate: false, testScreen: false)
            == .init(order: .orderFront, activatesApp: true))
        #expect(WindowActivation.plan(.reopen, noActivate: true, testScreen: false)
            == .init(order: .orderFrontRegardless, activatesApp: false))
    }
}
