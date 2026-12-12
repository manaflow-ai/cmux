import Foundation

/// The setup guide's words (Localizable.xcstrings in this module): one short line each.
public struct IPhoneSetupStrings {
    // The guide.
    public static var title: String { t("phone.setup.title", "Set Up iPhone Use") }
    public static var intro: String {
        t("phone.setup.intro", "Pick any one way. For a real iPhone, cmux uses the first one that’s ready, or the one you choose.")
    }
    public static func forPhone(_ name: String) -> String { String(format: t("phone.setup.forPhone", "For %@"), name) }
    public static var noPhone: String {
        t("phone.setup.noPhone", "Connect an iPhone with a cable to see what each way still needs.")
    }
    public static var or: String { t("phone.setup.or", "or") }
    public static var useThis: String { t("phone.setup.useThis", "Use This") }
    public static var using: String { t("phone.setup.using", "Chosen") }
    public static var useAutomatic: String { t("phone.setup.useAutomatic", "Use Automatic") }
    public static var automaticLine: String {
        t("phone.setup.automaticLine", "Automatic: Developer, then Bluetooth, then iPhone Mirroring.")
    }
    public static func chosenLine(_ way: String) -> String {
        String(format: t("phone.setup.chosenLine", "cmux uses %@ for real iPhones."), way)
    }
    public static var checkAgain: String { t("phone.setup.checkAgain", "Check Again") }
    public static var done: String { t("phone.setup.done", "Done") }

    // Ways.
    public static func name(_ way: IPhoneSetupGuide.Way) -> String {
        switch way {
        case .simulator: t("phone.setup.simulator", "Simulator")
        case .mirroring: t("phone.setup.mirroring", "iPhone Mirroring")
        case .bluetooth: t("phone.setup.bluetooth", "Bluetooth")
        case .xctest: t("phone.setup.developer", "Developer")
        }
    }
    public static func summary(_ way: IPhoneSetupGuide.Way) -> String {
        switch way {
        case .simulator:
            t("phone.setup.simulator.summary", "A virtual iPhone on this Mac. Nothing to set up; agents use the simulator tools. It doesn’t control a real iPhone.")
        case .mirroring:
            t("phone.setup.mirroring.summary", "Apple’s iPhone Mirroring window. A one-time setup, one iPhone at a time.")
        case .bluetooth:
            t("phone.setup.bluetooth.summary", "This Mac acts as a keyboard and pointer. No Developer Mode, nothing installed.")
        case .xctest:
            t("phone.setup.developer.summary", "cmux installs its driver app on the iPhone. The fastest and most reliable way.")
        }
    }

    // States.
    public static var ready: String { t("phone.setup.ready", "Ready") }
    public static var active: String { t("phone.setup.active", "In Use") }
    public static var needsSetup: String { t("phone.setup.needsSetup", "Needs Setup") }
    public static var unavailable: String { t("phone.setup.unavailable", "Not Available") }
    public static var connectPhone: String { t("phone.setup.connectPhone", "No iPhone") }
    static var notInThisBuild: String { t("phone.setup.notInThisBuild", "This build of cmux can’t drive iPhones this way.") }

    // Steps.
    static var computerUse: String { t("phone.setup.step.computerUse", "Turn on Computer Use in cmux") }
    static var mirroringPermission: String {
        t("phone.setup.step.mirroringPermission", "Allow cmux Remote Screen Recording and Accessibility")
    }
    static var mirroringConnect: String {
        t("phone.setup.step.mirroringConnect", "Set up iPhone Mirroring on this Mac with this iPhone")
    }
    static var mirroringNote: String {
        t("phone.setup.note.mirroring", "The iPhone stays locked while it’s mirrored.")
    }
    static var bluetoothPermission: String { t("phone.setup.step.bluetoothPermission", "Allow cmux Remote to use Bluetooth") }
    static var cableAndTrust: String {
        t("phone.setup.step.cableAndTrust", "Connect the iPhone with a cable, unlock it and tap Trust")
    }
    static var bluetoothPair: String {
        t("phone.setup.step.bluetoothPair", "On the iPhone, open Settings > Bluetooth and tap Pair")
    }
    static var assistiveTouch: String {
        t("phone.setup.note.assistiveTouch", "Turn on AssistiveTouch: Settings > Accessibility > Touch.")
    }
    static var cable: String { t("phone.setup.step.cable", "Connect the iPhone with a cable") }
    static var developerMode: String {
        t("phone.setup.step.developerMode", "Turn on Developer Mode in Settings > Privacy & Security, then restart")
    }
    static var trustMac: String { t("phone.setup.step.trustMac", "Unlock the iPhone and tap Trust") }
    static var installDriver: String { t("phone.setup.step.installDriver", "Install the cmux driver on the iPhone") }
    static var trustDeveloper: String {
        t("phone.setup.step.trustDeveloper", "Trust the cmux developer in Settings > General > VPN & Device Management")
    }
    static var uiAutomation: String {
        t("phone.setup.step.uiAutomation", "Turn on Settings > Developer > Enable UI Automation")
    }

    // Mac-side buttons.
    public static func button(_ step: IPhoneSetupGuide.MacStep) -> String {
        switch step {
        case .setUpComputerUse: t("phone.setup.action.computerUse", "Set Up Computer Use…")
        case .openScreenRecording, .openBluetoothPrivacy: t("phone.setup.action.privacy", "Open Privacy Settings")
        case .openMirroring: t("phone.setup.action.mirroring", "Open iPhone Mirroring")
        case .startPairing: t("phone.setup.action.pair", "Start Pairing")
        case .installDriver: t("phone.setup.action.install", "Install Driver")
        }
    }

    // The phone tab.
    public static var tabLink: String { t("phone.setup.tabLink", "Set up iPhone Use…") }
    public static var tabNeedsSetup: String { t("phone.setup.tabNeedsSetup", "No way to drive this iPhone is set up yet.") }
    public static func tabDriver(_ way: String) -> String { String(format: t("phone.setup.tabDriver", "Driven by %@"), way) }
    public static var dismiss: String { t("phone.setup.dismiss", "Dismiss") }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
