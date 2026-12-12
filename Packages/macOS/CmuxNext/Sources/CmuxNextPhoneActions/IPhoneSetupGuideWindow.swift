public import AppKit
public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextWakeups
public import CmuxNextPhone
public import CmuxNextSettings

/// Set Up iPhone (`phone.setupGuide`, plans/cmux-next/iphone-use.md): one small window with the Bluetooth onboarding
/// (``IPhoneSetupGuideView``) for one real iPhone, opened from the phone tab's link, Settings >
/// iPhone Use, the palette or `cmux phone setup`. Never on its own: nothing pops it at launch. While it is open it
/// reads the steps again every few seconds, so each one turns done as the person does it.
@MainActor
public final class IPhoneSetupGuideWindow: NSObject, NSWindowDelegate {
    /// What the guide does on the Mac, from the app.
    public struct Host {
        /// Asks for Bluetooth through the Mac's Bluetooth helper's existing grant path (macOS asks once, never twice).
        public var allowBluetooth: @MainActor () -> Void
        /// Starts the Mac's Bluetooth helper when it isn't running (it asks for its permissions itself).
        public var startBluetoothHelper: @MainActor () -> Void
        /// Shows the phone in its tab.
        public var showPhone: @MainActor (PhoneDeviceID) -> Void
        /// The app's blocking-work lanes: the Mac's Bluetooth and the phone's cable answer are read there.
        public var work: BackgroundWork
        /// Opens System Settings without bringing it over the person's work (tests record it).
        public var open: (@MainActor (URL) -> Void)?

        public init(allowBluetooth: @escaping @MainActor () -> Void, startBluetoothHelper: @escaping @MainActor () -> Void,
                    showPhone: @escaping @MainActor (PhoneDeviceID) -> Void, work: BackgroundWork, open: (@MainActor (URL) -> Void)? = nil) {
            self.allowBluetooth = allowBluetooth
            self.startBluetoothHelper = startBluetoothHelper
            self.showPhone = showPhone
            self.work = work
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
    /// The phone asked for; nil: the first connected real iPhone.
    private var asked: PhoneDeviceID?
    private var facts = IPhoneSetupGuide.Facts(phone: nil, looked: false)
    /// The pointer checks the person answered, per phone, for this run of the app.
    private var pointer: [PhoneDeviceID: IPhoneSetupGuide.PointerCheck] = [:]
    private var refresh: Task<Void, Never>?

    public init(phones: PhoneService, host: Host) {
        self.phones = phones
        self.host = host
    }

    /// Shows the guide for `phone` (nil: the first connected real iPhone). `key`: the person's own run makes it the
    /// key window; any other run puts it in front of cmux's windows without taking the keys.
    public func show(_ phone: PhoneDeviceID?, key: Bool) {
        asked = phone
        // Until the first look finishes the guide says it is looking, never "no iPhone".
        facts = IPhoneSetupGuide.Facts(phone: nil, looked: false, setting: phones.drivers.setting, macName: facts.macName)
        let view = self.view ?? makeWindow()
        view.notice = nil
        redraw()
        guard let window else { return }
        if key { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        follow()
    }

    /// The real iPhone to set up: the one asked for, else a connected one, else any listed.
    static func pick(_ devices: [PhoneDevice], asked: PhoneDeviceID?) -> PhoneDevice? {
        let real = devices.filter { $0.mode == .device }
        if let asked, let device = real.first(where: { $0.id == asked }) { return device }
        return real.first { $0.state == .ready } ?? real.first
    }

    func redraw() {
        var facts = facts
        if let id = facts.phone?.id { facts.pointer = pointer[id] ?? .untested }
        facts.setting = phones.drivers.setting
        view?.show(IPhoneSetupGuide.make(facts))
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

    /// Lists phones, reads this Mac's Bluetooth, asks the phone over the cable whether it trusts this Mac (apart from
    /// Bluetooth, so a phone shows by name even while Bluetooth can't be used), and asks the Bluetooth driver (its
    /// readiness publishes the Mac's keyboard and pointer, so the phone can pair), then redraws.
    func check() async {
        _ = try? await phones.reload()
        var next = facts
        next.looked = true
        next.phone = Self.pick(phones.devices, asked: asked)
        next.macBluetoothOn = await IPhoneSetupGuide.macBluetoothOn(on: host.work)
        if next.macName == "Mac" { next.macName = await MacName().computerName() }
        if let id = next.phone?.id {
            next.trusted = await IPhoneSetupGuide.cableTrusted(id.raw, on: host.work)
            next.readiness = await phones.drivers.refreshReadiness(id.raw)[.bluetooth]
        } else {
            next.trusted = nil
            next.readiness = nil
        }
        if next.readiness == .ready { next.pairing = false }
        guard !Task.isCancelled else { return }
        facts = next
        redraw()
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
        view?.notice = nil
        let id = facts.phone?.id
        switch step {
        case .openBluetooth: host.openURL(Self.bluetoothSettings)
        case .allowBluetooth: host.allowBluetooth()
        case .startBluetoothHelper: host.startBluetoothHelper()
        case .startPairing:
            // Checking again publishes the Mac's keyboard and pointer and tries to connect; the poll then waits.
            facts.pairing = true
            redraw()
            follow()
        case .testPointer:
            guard let id else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await phones.send(.tap(IPhoneSetupGuide.pointerTestPoint), to: id)
                    pointer[id] = .asking
                } catch {
                    view?.notice = IPhoneSetupGuide.sentence(for: error)
                }
                redraw()
            }
        case .pointerSeen: if let id { pointer[id] = .seen; redraw() }
        case .pointerNotSeen: if let id { pointer[id] = .notSeen; redraw() }
        case .tryIt: if let id { host.showPhone(id) }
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
                            requestBluetooth: @escaping @MainActor () -> Void, work: BackgroundWork) {
        let guide = IPhoneSetupGuideWindow(phones: phones, host: .init(
            allowBluetooth: requestBluetooth,
            // The helper that holds the Mac's system grants starts through its own setup, which asks for them.
            startBluetoothHelper: { [weak registry] in
                _ = registry?.perform("palette.computerUse.setup", invocation: ActionInvocation(origin: .user))
            },
            showPhone: { [weak registry] id in
                _ = registry?.perform("phone.show", invocation: ActionInvocation(arguments: ["device": .string(id.description)], origin: .user))
            },
            work: work))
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
