public import AppKit
public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextPhone
public import CmuxNextSettings

/// Set Up iPhone (`phone.setupGuide`, plans/cmux-next/iphone-use.md): one small window with the Bluetooth onboarding
/// (``IPhoneSetupGuideView``) for one real iPhone, opened from the phone tab's link, Settings > Computer Use >
/// iPhone Use, the palette or `cmux phone setup`. Never on its own: nothing pops it at launch. While it is open it
/// reads the steps again every few seconds, so each one turns done as the person does it.
@MainActor
public final class IPhoneSetupGuideWindow: NSObject, NSWindowDelegate {
    /// What the guide does on the Mac, from the app.
    public struct Host {
        public var setUpComputerUse: @MainActor () -> Void
        /// Asks the Computer Use helper for Bluetooth through the existing grant path (macOS asks the helper once).
        public var allowBluetooth: @MainActor () -> Void
        /// Shows the phone in its tab.
        public var showPhone: @MainActor (PhoneDeviceID) -> Void
        /// Whether this Mac's Bluetooth is on (``IPhoneSetupGuide/macBluetoothOn(on:)`` on the app's work lanes).
        public var macBluetoothOn: @MainActor () async -> Bool?
        /// Opens System Settings without bringing it over the person's work (tests record it).
        public var open: (@MainActor (URL) -> Void)?

        public init(setUpComputerUse: @escaping @MainActor () -> Void, allowBluetooth: @escaping @MainActor () -> Void,
                    showPhone: @escaping @MainActor (PhoneDeviceID) -> Void, macBluetoothOn: @escaping @MainActor () async -> Bool?,
                    open: (@MainActor (URL) -> Void)? = nil) {
            self.setUpComputerUse = setUpComputerUse
            self.allowBluetooth = allowBluetooth
            self.showPhone = showPhone
            self.macBluetoothOn = macBluetoothOn
            self.open = open
        }

        func openURL(_ url: URL) {
            if let open { open(url) } else { NSWorkspace.shared.openInBackground(url) }
        }
    }

    /// How often an open guide reads the steps again.
    static let refreshEvery: Duration = .seconds(5)

    private let phones: PhoneService
    private let host: Host
    private var window: NSPanel?
    private var view: IPhoneSetupGuideView?
    private var phone: PhoneDeviceID?
    private var macBluetoothOn: Bool?
    private var refresh: Task<Void, Never>?
    /// This Mac's name as the phone lists it under Bluetooth (read off the main actor on the first check).
    private var macName = "Mac"

    public init(phones: PhoneService, host: Host) {
        self.phones = phones
        self.host = host
    }

    /// Shows the guide for `phone` (nil: the first real iPhone, if any). `key`: the person's own run makes it the key
    /// window; any other run puts it in front of cmux's windows without taking the keys.
    public func show(_ phone: PhoneDeviceID?, key: Bool) {
        self.phone = phone ?? phones.devices.first { $0.mode == .device }?.id
        let view = self.view ?? makeWindow()
        view.notice = nil
        view.show(guide())
        guard let window else { return }
        if key { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        follow()
    }

    /// The guide from the readiness last read for the phone shown.
    func guide() -> IPhoneSetupGuide {
        let device = phone.flatMap { id in phones.devices.first { $0.id == id } } ?? phones.devices.first { $0.mode == .device }
        let readiness = device.flatMap { phones.drivers.lastReadiness($0.id.raw)[.bluetooth] }
        return IPhoneSetupGuide.make(phone: device, readiness: readiness, macBluetoothOn: macBluetoothOn,
                                     setting: phones.drivers.setting, macName: macName)
    }

    /// Reads the steps now and then every ``refreshEvery`` while the window is open.
    func follow() {
        refresh?.cancel()
        refresh = Task { [weak self] in
            // wakeup-allow: only while the guide is open; the phone's Trust and Pair taps send cmux no event.
            while !Task.isCancelled {
                await self?.check()
                // wakeup-allow: the same open-window poll, cancelled when the window closes.
                try? await Task.sleep(for: Self.refreshEvery)
            }
        }
    }

    /// Lists phones, reads this Mac's Bluetooth and asks the driver again (the Bluetooth driver's readiness starts the
    /// Mac's keyboard and pointer, so a phone can pair with it), then redraws.
    func check() async {
        _ = try? await phones.reload()
        macBluetoothOn = await host.macBluetoothOn()
        if macName == "Mac" { macName = await MacName().computerName() }
        if phone == nil { phone = phones.devices.first { $0.mode == .device }?.id }
        if let id = phone, id.mode == .device { await phones.drivers.refreshReadiness(id.raw) }
        guard !Task.isCancelled else { return }
        view?.show(guide())
    }

    private func makeWindow() -> IPhoneSetupGuideView {
        let view = IPhoneSetupGuideView()
        view.onDone = { [weak self] in self?.window?.close() }
        view.onCheckAgain = { [weak self] in self?.view?.notice = nil; self?.follow() }
        view.onStep = { [weak self] step in self?.run(step) }
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        view.translatesAutoresizingMaskIntoConstraints = false
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: IPhoneSetupGuideView.width, height: 620),
                            styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow], backing: .buffered, defer: false)
        panel.title = IPhoneSetupStrings.title
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.identifier = NSUserInterfaceItemIdentifier("cmux.phone.setupGuide")
        panel.contentView = scroll
        panel.delegate = self
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            view.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        ])
        panel.center()
        window = panel
        self.view = view
        return view
    }

    public func windowWillClose(_ notification: Notification) {
        refresh?.cancel()
        refresh = nil
    }

    private func run(_ step: IPhoneSetupGuide.MacStep) {
        switch step {
        case .openBluetooth: host.openURL(Self.bluetoothSettings)
        case .setUpComputerUse: host.setUpComputerUse()
        case .allowBluetooth: host.allowBluetooth()
        case .startPairing: follow()
        case .tryIt: if let phone { host.showPhone(phone) }
        }
    }

    static let bluetoothSettings = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!
}

/// Binds `phone.setupGuide` (shows the guide for `device`, or the first real iPhone) and keeps the real-phone drivers
/// on the person's `iphoneUse.driver`. The guide window lives as long as the registry's handler.
@MainActor
public struct IPhoneSetupGuideActions {
    public init() {}
    public static func wire(into registry: ActionRegistry, phones: PhoneService, settings: @escaping @MainActor () -> SettingsController?,
                            requestBluetooth: @escaping @MainActor () -> Void, macBluetoothOn: @escaping @MainActor () async -> Bool?) {
        let guide = IPhoneSetupGuideWindow(phones: phones, host: .init(
            setUpComputerUse: { [weak registry] in
                _ = registry?.perform("palette.computerUse.setup", invocation: ActionInvocation(origin: .user))
            },
            allowBluetooth: requestBluetooth,
            showPhone: { [weak registry] id in
                _ = registry?.perform("phone.show", invocation: ActionInvocation(arguments: ["device": .string(id.description)], origin: .user))
            },
            macBluetoothOn: macBluetoothOn))
        registry.bindEffect("phone.setupGuide", effect: { invocation in
            let device = invocation["device"]?.stringValue.flatMap(PhoneDeviceID.init)
            guide.show(device, key: invocation.origin == .user)
            return .done
        })
        phones.openSetupGuide = { id in guide.show(id, key: true) }
        // task-owner: the app's life; the drivers read the person's choice on every call.
        Task {
            for await raw in ObservationStream({ settings()?.snapshot.iphoneUse.driver.rawValue ?? IPhoneDriverSetting.default.rawValue }) {
                phones.drivers.setting = IPhoneDriverSetting(rawValue: raw) ?? .default
            }
        }
    }
}
