public import AppKit
public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextPhone
public import CmuxNextSettings

/// Set Up iPhone Use (`phone.setupGuide`, plans/cmux-next/iphone-use.md): one small window with the guide
/// (``IPhoneSetupGuideView``) for one real iPhone, opened from the phone tab's link, Settings > Computer Use >
/// iPhone Use, the palette or `cmux phone setup`. Never on its own: nothing pops it at launch. Its buttons do the
/// Mac-side steps; "Use This" writes `iphoneUse.driver`.
@MainActor
public final class IPhoneSetupGuideWindow: NSObject, NSWindowDelegate {
    /// What the guide does on the Mac, from the app (settings, Computer Use setup, opening System Settings).
    public struct Host {
        public var setDriver: @MainActor (IPhoneDriverSetting) async throws -> Void
        public var setUpComputerUse: @MainActor () -> Void
        /// Opens System Settings or an app without bringing it forward over the person's work (tests record it).
        public var open: (@MainActor (URL) -> Void)?

        public init(setDriver: @escaping @MainActor (IPhoneDriverSetting) async throws -> Void,
                    setUpComputerUse: @escaping @MainActor () -> Void, open: (@MainActor (URL) -> Void)? = nil) {
            self.setDriver = setDriver
            self.setUpComputerUse = setUpComputerUse
            self.open = open
        }

        func openURL(_ url: URL) {
            if let open { open(url) } else { NSWorkspace.shared.openInBackground(url) }
        }
    }

    private let phones: PhoneService
    private let host: Host
    private var window: NSPanel?
    private var view: IPhoneSetupGuideView?
    private var phone: PhoneDeviceID?
    private var refresh: Task<Void, Never>?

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
        view.show(guide(fresh: false))
        guard let window else { return }
        if key { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        check()
    }

    /// The guide from the readiness last read (`fresh`: false) for the phone shown.
    func guide(fresh: Bool) -> IPhoneSetupGuide {
        let device = phone.flatMap { id in phones.devices.first { $0.id == id } }
        let readiness = device.map { phones.drivers.lastReadiness($0.id.raw) } ?? [:]
        return IPhoneSetupGuide.make(phone: device, readiness: readiness, setting: phones.drivers.setting)
    }

    /// Lists phones and asks every driver again, then redraws.
    func check() {
        refresh?.cancel()
        refresh = Task { [weak self] in
            guard let self else { return }
            _ = try? await phones.reload()
            if let id = phone, id.mode == .device { await phones.drivers.refreshReadiness(id.raw) }
            guard !Task.isCancelled else { return }
            view?.show(guide(fresh: true))
        }
    }

    private func makeWindow() -> IPhoneSetupGuideView {
        let view = IPhoneSetupGuideView()
        view.onDone = { [weak self] in self?.window?.close() }
        view.onCheckAgain = { [weak self] in self?.view?.notice = nil; self?.check() }
        view.onUse = { [weak self] setting in self?.use(setting) }
        view.onStep = { [weak self] step in self?.run(step) }
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        view.translatesAutoresizingMaskIntoConstraints = false
        let height: CGFloat = 640
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: IPhoneSetupGuideView.width, height: height),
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
    }

    // MARK: buttons

    private func use(_ setting: IPhoneDriverSetting) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await host.setDriver(setting)
                phones.drivers.setting = setting
            } catch {
                view?.notice = IPhoneSetupGuide.sentence(for: error)
            }
            view?.show(guide(fresh: false))
        }
    }

    private func run(_ step: IPhoneSetupGuide.MacStep) {
        switch step {
        case .setUpComputerUse: host.setUpComputerUse()
        case .openScreenRecording: host.openURL(Self.privacy("Privacy_ScreenCapture"))
        case .openBluetoothPrivacy: host.openURL(Self.privacy("Privacy_Bluetooth"))
        case .openMirroring: host.openURL(Self.mirroringApp)
        case .startPairing:
            // The Bluetooth driver's readiness starts this Mac's keyboard and pointer, so the phone can pair with it.
            check()
        case .installDriver:
            guard let id = phone, id.mode == .device,
                  let driver = phones.drivers.drivers.all.first(where: { $0.kind == .xctest }) as? XCTestIPhoneDriver else { return }
            Task { [weak self] in
                do { try await driver.start(id.raw) } catch { self?.view?.notice = IPhoneSetupGuide.sentence(for: error) }
                self?.check()
            }
        }
    }

    static func privacy(_ anchor: String) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }

    static let mirroringApp = URL(fileURLWithPath: "/System/Applications/iPhone Mirroring.app")
}

/// Binds `phone.setupGuide` (shows the guide for `device`, or the first real iPhone) and keeps the real-phone drivers
/// on the person's `iphoneUse.driver`. The guide window lives as long as the registry's handler.
@MainActor
public struct IPhoneSetupGuideActions {
    public init() {}
    public static func wire(into registry: ActionRegistry, phones: PhoneService, settings: @escaping @MainActor () -> SettingsController?) {
        let guide = IPhoneSetupGuideWindow(phones: phones, host: .init(
            setDriver: { setting in
                try await settings()?.setSetting(at: IPhoneUseSettings.driverPath, to: CmuxNextSettings.JSONValue.string(setting.rawValue), by: .user)
            },
            setUpComputerUse: { [weak registry] in
                _ = registry?.perform("palette.computerUse.setup", invocation: ActionInvocation(origin: .user))
            }))
        registry.bindEffect("phone.setupGuide", effect: { invocation in
            let device = invocation["device"]?.stringValue.flatMap(PhoneDeviceID.init)
            guide.show(device, key: invocation.origin == .user)
            return .done
        })
        phones.openSetupGuide = { id in guide.show(id, key: true) }
        // task-owner: the app's life; the drivers read the person's choice on every call.
        Task {
            for await raw in ObservationStream({ settings()?.snapshot.iphoneUse.driver.rawValue ?? "auto" }) {
                phones.drivers.setting = IPhoneDriverSetting(rawValue: raw) ?? .auto
            }
        }
    }
}
