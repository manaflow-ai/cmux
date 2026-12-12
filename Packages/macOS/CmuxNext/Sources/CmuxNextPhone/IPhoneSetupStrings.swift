import Foundation

/// Set Up iPhone's words (Localizable.xcstrings in this module): one short line each.
public struct IPhoneSetupStrings {
    public static var title: String { t("phone.setup.title", "Set Up iPhone") }
    public static var intro: String {
        t("phone.setup.intro",
          "cmux controls your iPhone over Bluetooth, like a keyboard and mouse, and sees its screen over the cable. Set up once; after that it connects by itself.")
    }
    public static func forPhone(_ name: String) -> String { String(format: t("phone.setup.forPhone", "For %@"), name) }
    public static var looking: String { t("phone.setup.looking", "Looking for your iPhone…") }
    public static var noPhone: String { t("phone.setup.noPhone", "No iPhone connected yet.") }
    public static var readyTitle: String { t("phone.setup.readyTitle", "Your iPhone is set up") }
    public static var readyBody: String {
        t("phone.setup.readyBody", "Try it: ask an agent “Use iPhone Use to open Settings on my iPhone.”")
    }
    public static func otherDriver(_ driver: String) -> String {
        String(format: t("phone.setup.otherDriver", "The iphoneUse.driver setting uses %@ instead of Bluetooth."), driver)
    }
    public static var simulatorFootnote: String {
        t("phone.setup.simulatorFootnote", "To try with a simulator, ask an agent to use Computer Use.")
    }
    public static var checkAgain: String { t("phone.setup.checkAgain", "Check Again") }
    public static var done: String { t("phone.setup.done", "Done") }

    // Step states, for VoiceOver.
    public static var stepDone: String { t("phone.setup.stepDone", "Done") }
    public static var stepNow: String { t("phone.setup.stepNow", "Next") }

    // Steps: a title, and a line that says what to do and what to expect.
    public static func title(_ step: IPhoneSetupGuide.StepID) -> String {
        switch step {
        case .cableAndTrust: t("phone.setup.step.cableAndTrust", "Plug in your iPhone and tap Trust")
        case .allowBluetooth: t("phone.setup.step.allowBluetooth", "Allow cmux to use Bluetooth")
        case .pair: t("phone.setup.step.pair", "Pair your iPhone with this Mac")
        case .assistiveTouch: t("phone.setup.step.assistiveTouch", "Turn on AssistiveTouch")
        }
    }

    public static func detail(_ step: IPhoneSetupGuide.StepID, macName: String) -> String {
        switch step {
        case .cableAndTrust:
            t("phone.setup.step.cableAndTrust.detail",
              "Connect it to this Mac with a cable, unlock it, and tap Trust on the iPhone. Its name then shows at the top of this window.")
        case .allowBluetooth:
            t("phone.setup.step.allowBluetooth.detail", "Click Allow Bluetooth. macOS asks once.")
        case .pair:
            String(format: t("phone.setup.step.pair.detail",
                             "Click Start Pairing. Then on your iPhone, open Settings > Bluetooth, tap “%@” under Other Devices, and tap Pair. This step is done when they connect; after that this Mac reconnects by itself."),
                   macName)
        case .assistiveTouch:
            t("phone.setup.step.assistiveTouch.detail",
              "On your iPhone, open Settings > Accessibility > Touch > AssistiveTouch and turn it on. Turning on Show Onscreen Keyboard there is recommended. Then click Test.")
        }
    }

    public static func note(_ note: IPhoneSetupGuide.Note) -> String {
        switch note {
        case .macBluetoothOff: t("phone.setup.note.macBluetoothOff", "Bluetooth is off on this Mac. Turn it on to go on.")
        case .waitingForPair: t("phone.setup.note.waitingForPair", "Waiting for the Pair tap on your iPhone…")
        case .askPointer: t("phone.setup.note.askPointer", "Did a round pointer show at the top of your iPhone’s screen?")
        case .noPointer: t("phone.setup.note.noPointer", "No pointer: check that AssistiveTouch is on, then test again.")
        }
    }

    public static var unavailableTitle: String { t("phone.setup.unavailableTitle", "This Mac can’t drive an iPhone over Bluetooth") }

    // Buttons.
    public static func button(_ step: IPhoneSetupGuide.MacStep) -> String {
        switch step {
        case .openBluetooth: t("phone.setup.action.openBluetooth", "Open Bluetooth Settings")
        case .allowBluetooth, .startBluetoothHelper: t("phone.setup.action.allowBluetooth", "Allow Bluetooth")
        case .startPairing: t("phone.setup.action.pair", "Start Pairing")
        case .testPointer: t("phone.setup.action.test", "Test")
        case .pointerSeen: t("phone.setup.action.pointerSeen", "Yes, I See It")
        case .pointerNotSeen: t("phone.setup.action.pointerNotSeen", "No")
        case .tryIt: t("phone.setup.action.tryIt", "Show iPhone")
        }
    }

    // The phone tab.
    public static var tabLink: String { t("phone.setup.tabLink", "Set up iPhone…") }
    public static var tabNeedsSetup: String { t("phone.setup.tabNeedsSetup", "This iPhone isn’t set up for agents yet.") }
    public static func tabDriver(_ way: String) -> String { String(format: t("phone.setup.tabDriver", "Driven by %@"), way) }
    public static func driverName(_ kind: IPhoneDriverKind) -> String {
        switch kind {
        case .bluetooth: t("phone.setup.driver.bluetooth", "Bluetooth")
        case .xctest: t("phone.setup.driver.developer", "Developer")
        case .mirroring: t("phone.setup.driver.mirroring", "iPhone Mirroring")
        }
    }
    public static var dismiss: String { t("phone.setup.dismiss", "Dismiss") }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
