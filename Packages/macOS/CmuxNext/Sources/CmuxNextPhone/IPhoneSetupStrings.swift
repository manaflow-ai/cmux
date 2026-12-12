import Foundation

/// Set Up iPhone's words (Localizable.xcstrings in this module): one short line each.
public struct IPhoneSetupStrings {
    public static var title: String { t("phone.setup.title", "Set Up iPhone") }
    public static var intro: String {
        t("phone.setup.intro", "cmux drives your iPhone as a Bluetooth keyboard and pointer. Nothing is installed on the iPhone.")
    }
    public static func forPhone(_ name: String) -> String { String(format: t("phone.setup.forPhone", "For %@"), name) }
    public static var noPhone: String { t("phone.setup.noPhone", "Connect an iPhone with a cable to start.") }
    public static var readyTitle: String { t("phone.setup.readyTitle", "Your iPhone is ready") }
    public static var readyBody: String {
        t("phone.setup.readyBody", "Click its screen in the phone tab: the iPhone’s pointer moves and taps. If no pointer shows, turn on AssistiveTouch.")
    }
    public static func otherDriver(_ driver: String) -> String {
        String(format: t("phone.setup.otherDriver", "The iphoneUse.driver setting uses %@ instead of Bluetooth."), driver)
    }
    public static var simulatorFootnote: String {
        t("phone.setup.simulatorFootnote", "To try with a simulator, ask an agent to use Computer Use.")
    }
    public static var checkAgain: String { t("phone.setup.checkAgain", "Check Again") }
    public static var done: String { t("phone.setup.done", "Done") }

    // Step states.
    public static var stepDone: String { t("phone.setup.stepDone", "Done") }
    public static var stepNow: String { t("phone.setup.stepNow", "Next") }

    // Steps: a title, and a line that says what to do.
    public static func title(_ step: IPhoneSetupGuide.StepID) -> String {
        switch step {
        case .bluetoothOn: t("phone.setup.step.bluetoothOn", "Turn on Bluetooth on this Mac")
        case .allowBluetooth: t("phone.setup.step.allowBluetooth", "Allow Bluetooth for cmux")
        case .cableAndTrust: t("phone.setup.step.cableAndTrust", "Plug in the iPhone and tap Trust")
        case .pair: t("phone.setup.step.pair", "Pair the iPhone once")
        case .assistiveTouch: t("phone.setup.step.assistiveTouch", "Turn on AssistiveTouch")
        }
    }

    public static func detail(_ step: IPhoneSetupGuide.StepID, macName: String) -> String {
        switch step {
        case .bluetoothOn: t("phone.setup.step.bluetoothOn.detail", "System Settings > Bluetooth.")
        case .allowBluetooth:
            t("phone.setup.step.allowBluetooth.detail", "cmux Remote, the Computer Use helper, is the keyboard and pointer. macOS asks once.")
        case .cableAndTrust:
            t("phone.setup.step.cableAndTrust.detail", "Once, with a cable. Unlock the iPhone and tap Trust. cmux takes screenshots over the cable.")
        case .pair:
            String(format: t("phone.setup.step.pair.detail",
                             "On the iPhone, open Settings > Bluetooth, tap “%@” under Other Devices, then Pair. After this the Mac reconnects by itself."),
                   macName)
        case .assistiveTouch:
            t("phone.setup.step.assistiveTouch.detail",
              "On the iPhone: Settings > Accessibility > Touch > AssistiveTouch. Turning on Show Onscreen Keyboard there is recommended.")
        }
    }

    public static var unavailableTitle: String { t("phone.setup.unavailableTitle", "This Mac can’t drive an iPhone over Bluetooth") }

    // Mac-side buttons.
    public static func button(_ step: IPhoneSetupGuide.MacStep) -> String {
        switch step {
        case .openBluetooth: t("phone.setup.action.openBluetooth", "Open Bluetooth Settings")
        case .setUpComputerUse: t("phone.setup.action.computerUse", "Set Up Computer Use…")
        case .allowBluetooth: t("phone.setup.action.allowBluetooth", "Allow Bluetooth")
        case .startPairing: t("phone.setup.action.pair", "Start Pairing")
        case .tryIt: t("phone.setup.action.tryIt", "Try It")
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
