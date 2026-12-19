public import AppKit
import CmuxNextCompat

/// The phone tab: a device picker and action bar over the phone's screen.
/// A booted iOS simulator shows live (its IOSurface, frames from SimulatorKit)
/// and takes clicks, drags and typing. Other phones show a still frame
/// refreshed after every change the service reports; there is no timer.
/// Frames stop while the tab is hidden.
@MainActor
public final class PhoneTabView: NSView {
    let service: PhoneService
    private(set) var deviceID: PhoneDeviceID?
    let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    let bootButton = NSButton()
    let homeButton = NSButton()
    let lockButton = NSButton()
    let switcherButton = NSButton()
    let shotButton = NSButton()
    let recordButton = NSButton()
    let sendButton = NSButton()
    let notesField = NSTextField()
    /// The dock controls this phone and state call for; ``fitDock()`` shows as many as the pane fits.
    var dockWanted: [NSView] = []
    /// The hairline between the dock's hardware buttons and its capture buttons.
    let dockDivider = PhoneTabChrome.divider()
    let screen = PhoneScreenView(frame: .zero)
    /// The simulator streaming into ``screen`` now, if any.
    private var liveUDID: String?
    /// This tab's watch of that simulator's frames.
    private var liveWatch: SimulatorKitHID.ScreenWatch?
    /// The Android phone streaming into ``screen`` now, if any.
    private var androidStream: (id: PhoneDeviceID, stream: AndroidScreenStream)?
    /// The wired iPhone this tab streams, or tries to (``IPhoneScreenStream``); kept while hidden for its back-off.
    var iPhoneStream: IPhoneScreenStream?
    /// Where and when a touch on a still frame began (sent as one tap or swipe when it ends).
    private var stillTouch: (point: CGPoint, time: ContinuousClock.Instant)?
    /// The live simulator's finger, moved onto the bottom edge when it goes down in the bottom strip.
    var edgeSnap = PhoneEdgeSnap()
    /// The phone this tab is booting: its Boot stays off and its status says so until the boot ends.
    var bootingID: PhoneDeviceID?
    /// The tab closed: work that finishes later (a boot) starts nothing.
    private(set) var closed = false
    /// The last error the status line shows, so a screen that then works clears it.
    private var shownError: String?
    /// A wheel swipe is playing on the phone; notches meanwhile add up in ``wheelPending``.
    private var wheelBusy = false
    private var wheelPending: (from: CGPoint, to: CGPoint)?
    let status = NSTextField(labelWithString: "")
    /// "An agent is using this iPhone" with Stop (iPhone Use).
    let agentBanner = PhoneAgentBanner()
    /// The one next Bluetooth step for a real iPhone that isn't ready yet (iPhone Use).
    let setupLink = PhoneSetupLink()
    private var observation: Task<Void, Never>?
    private var iPhoneUseObservation: Task<Void, Never>?
    /// Redraws the Bluetooth step when the status read changes.
    private var statusObservation: Task<Void, Never>?
    private var frameLoad: Task<Void, Never>?

    /// - Parameter device: the phone to show first; nil picks the service's default.
    public init(service: PhoneService, device: PhoneDeviceID?) {
        self.service = service
        deviceID = device
        super.init(frame: .zero)
        notesField.focusRingType = .none
        build()
        buildSetupLink()
        buildAgentBanner()
        iPhoneUseObservation = followIPhoneUse()
        statusObservation = Task { [weak self] in
            guard let service = self?.service else { return }
            for await _ in ObservationStream({ service.bluetoothStatus }) { self?.syncSetupLink() }
        }
        observation = Task { [weak self] in
            guard let service = self?.service else { return }
            for await _ in ObservationStream({ (service.changeCount, service.devices.count) }) {
                guard let self else { return }
                self.syncControls()
                self.reloadFrame()
            }
        }
        Task { [weak self] in await self?.start() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Stops observing; the App calls this when the tab closes.
    public func close() {
        closed = true
        observation?.cancel()
        iPhoneUseObservation?.cancel()
        statusObservation?.cancel()
        frameLoad?.cancel()
        // The screen lifts a held finger or key first, while input still reaches the phone it showed.
        screen.close()
        stopLive()
    }

    /// The phone this tab shows, as the tab's restore route (`sim:<udid>`).
    public var route: String? { deviceID?.description }

    private func start() async {
        do {
            try await service.reload()
            if deviceID == nil { deviceID = try await service.defaultDevice().id }
        } catch {
            show(error)
        }
        syncControls()
        reloadFrame()
    }

    var selected: PhoneDevice? { service.devices.first { $0.id == deviceID } }

    func syncControls() {
        picker.removeAllItems()
        if service.devices.isEmpty {
            picker.addItem(withTitle: PhoneStrings.noPhones)
            picker.isEnabled = false
        } else {
            picker.isEnabled = true
            for section in PhonePickerSection.sections(service.devices) {
                if let header = section.header { picker.menu?.addItem(.sectionHeader(title: header)) }
                for device in section.devices {
                    picker.addItem(withTitle: device.pickerTitle)
                    picker.lastItem?.representedObject = device.id.description
                }
            }
            if let deviceID { picker.selectItem(at: picker.indexOfItem(withRepresentedObject: deviceID.description)) }
        }
        let caps = selected.map(service.capabilities) ?? []
        let ready = selected?.state.isReady == true
        let booting = bootingID != nil && bootingID == deviceID && !ready
        bootButton.isHidden = !caps.contains(.boot) || ready
        bootButton.isEnabled = !booting
        homeButton.isEnabled = ready
        lockButton.isEnabled = ready
        switcherButton.isEnabled = ready
        shotButton.isEnabled = ready && caps.contains(.screenshot)
        let recording = service.recording != nil
        PhoneTabChrome.setSymbol(recordButton, recording ? "stop.circle.fill" : "record.circle",
                                 title: recording ? PhoneStrings.stop : PhoneStrings.record)
        recordButton.contentTintColor = recording ? .systemRed : .labelColor
        recordButton.isEnabled = (ready && caps.contains(.recordVideo)) || recording
        // A recording's notes and Send to Chief join the dock only while it records.
        dockWanted = [shotButton, recordButton] + (caps.contains(.buttons) ? [homeButton, switcherButton, lockButton] : [])
            + (recording ? [notesField, sendButton] : [])
        fitDock()
        // A hint says what is true now, so one that stopped being true leaves (a booted phone kept "shut down").
        // A result or an error stays until the next one replaces it.
        let hint = recording ? PhoneStrings.recordingHint
            : booting ? PhoneStrings.booting
            : selected?.state == .shutdown ? PhoneStrings.shutDownHint
            : ready && !caps.contains(.touch) ? PhoneStrings.stillFrameHint : ""
        if status.stringValue.isEmpty || PhoneStrings.hints.contains(status.stringValue) { status.stringValue = hint }
        syncSetupLink()
    }

    override public func layout() {
        super.layout()
        fitDock()
    }

    func reloadFrame() {
        guard !closed else { return }
        guard let device = selected, device.state.isReady else {
            stopLive()
            screen.show(image: nil)
            return
        }
        if startLiveIfPossible(device) { return }
        frameLoad?.cancel()
        frameLoad = Task { [weak self, service] in
            do {
                let url = try await service.frame(device.id)
                let data = try await Self.read(url)
                guard !Task.isCancelled, let image = NSImage(data: data) else { return }
                self?.screen.show(image: image)
            } catch {
                self?.show(error)
            }
        }
    }

    /// A wired iPhone's stream sent its first frame: a still frame still loading would cover it, and an error from
    /// before no longer holds.
    func streamWentLive() {
        frameLoad?.cancel()
        frameLoad = nil
        if let shownError, status.stringValue == shownError { status.stringValue = "" }
        shownError = nil
    }

    nonisolated private static func read(_ url: URL) async throws -> Data {
        try Data(contentsOf: url)
    }

    /// A failure as one short sentence that says what to do (``PhoneErrorCopy``); the full detail goes to the log.
    func show(_ error: any Error) {
        status.stringValue = PhoneErrorCopy.forPerson(error)
        shownError = status.stringValue
    }

    public func select(_ id: PhoneDeviceID) {
        if id != deviceID {
            // The old phone's errors and hints are not this one's.
            status.stringValue = ""
            stopLive()
            // The old phone's last frame never stands in for the new one: the outline shows until it draws.
            screen.endVideo()
            screen.show(image: nil)
        }
        deviceID = id
        syncControls()
        reloadFrame()
        agentBanner.show(agentBannerState)
    }
}

extension PhoneTabView {
    /// Wires the screen's input and visibility to the service.
    func connectScreen() {
        screen.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            if visible { self.reloadFrame() } else { self.stopLive() }
        }
        screen.onTouch = { [weak self] phase, point in
            guard let self else { return }
            if let udid = self.liveUDID, let live = self.service.live {
                let point = self.edgeSnap.apply(phase, point)
                do { try live.touchNow(phase, x: point.x, y: point.y, udid: udid) } catch { self.show(error) }
                return
            }
            self.stillFrameTouch(phase, point)
        }
        screen.onIdleClick = { [weak self] in
            guard let self, !self.bootButton.isHidden, self.bootButton.isEnabled else { return }
            self.bootButton.performClick(nil)
        }
        screen.onSwipe = { [weak self] from, to in self?.wheelSwipe(from: from, to: to) }
        screen.onPaste = { [weak self] text in self?.paste(text) }
        screen.canPaste = { [weak self] in
            guard let self, let device = self.selected else { return false }
            return device.state.isReady && self.service.capabilities(device).contains(.pasteboard)
        }
        screen.onKey = { [weak self] code, down in
            guard let self, let udid = self.liveUDID, let live = self.service.live,
                  let usage = PhoneKeyboard().usage(forMacKeyCode: code) else { return false }
            do { try live.keyNow(usage, down: down, udid: udid) } catch { self.show(error) }
            return true
        }
    }

    /// Streams a booted simulator into the screen while the tab is visible. False when it cannot.
    func startLiveIfPossible(_ device: PhoneDevice) -> Bool {
        if device.mode.isAndroid { return startAndroidStream(device) }
        if device.mode == .device { return startIPhoneStream(device) }
        guard device.mode == .simulator, screen.isOnScreen, let live = service.live else { return false }
        if liveUDID == device.id.raw { return true }
        stopLive()
        do {
            liveWatch = try live.startScreen(device.id.raw) { [weak self] surface in self?.screen.show(surface: surface) }
            liveUDID = device.id.raw
            // The screen works now: an error from before (a boot or a screen that did not start) no longer holds.
            if let shownError, status.stringValue == shownError { status.stringValue = "" }
            shownError = nil
            return true
        } catch {
            show(error)
            return false
        }
    }

    /// A mouse wheel notch: one short swipe. Notches that come while one plays add up into the next,
    /// so a spun wheel never queues gestures that cross each other on the phone.
    private func wheelSwipe(from: CGPoint, to: CGPoint) {
        guard let device = selected, device.state.isReady, service.capabilities(device).contains(.touch) else { return }
        if wheelBusy {
            let carried = wheelPending.map { CGPoint(x: $0.to.x + to.x - from.x, y: $0.to.y + to.y - from.y) } ?? to
            wheelPending = (wheelPending?.from ?? from, CGPoint(x: min(max(carried.x, 0), 1), y: min(max(carried.y, 0), 1)))
            return
        }
        wheelBusy = true
        let id = device.id
        Task { [weak self] in
            guard let self else { return }
            do { try await self.service.touch(from: from, to: to, seconds: 0.12, on: id) } catch { self.show(error) }
            self.wheelBusy = false
            if let next = self.wheelPending {
                self.wheelPending = nil
                self.wheelSwipe(from: next.from, to: next.to)
            }
        }
    }

    /// Command-V on the screen: the Mac's clipboard goes onto the phone's, then the phone pastes it
    /// (Command-V on its hardware keyboard), so the text lands where the phone's caret is.
    private func paste(_ text: String) {
        guard let device = selected, device.state.isReady, service.capabilities(device).contains(.pasteboard) else { return }
        let id = device.id
        let udid = liveUDID
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.service.send(.pasteboard(text), to: id)
                if let udid, let live = self.service.live {
                    try await live.send(keys: [PhoneKeyStroke(usage: 0x19, command: true)], to: udid)
                } else {
                    try await self.service.send(.text(text), to: id)
                }
            } catch {
                self.show(error)
            }
        }
    }

    /// A still frame (Android, or iOS without SimulatorKit) takes the whole gesture at once when it ends.
    private func stillFrameTouch(_ phase: PhoneTouch.Phase, _ point: CGPoint) {
        guard let device = selected, service.capabilities(device).contains(.touch) else { return }
        switch phase {
        case .began: stillTouch = (point, .now)
        case .moved: break
        case .ended:
            guard let start = stillTouch else { return }
            stillTouch = nil
            let elapsed = ContinuousClock.now - start.time
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let id = device.id
            Task { [weak self] in
                guard let self else { return }
                do { try await self.service.touch(from: start.point, to: point, seconds: seconds, on: id) } catch { self.show(error) }
            }
        }
    }

    func stopLive() {
        // Anything held on the phone is let go while it still goes to that phone.
        screen.endInput()
        iPhoneStream?.unwanted()
        if let android = androidStream {
            android.stream.stop()
            androidStream = nil
            screen.endVideo()
        }
        guard liveUDID != nil else { return }
        if let liveWatch { service.live?.stopScreen(liveWatch) }
        liveWatch = nil
        liveUDID = nil
    }

    /// Streams an Android phone's screen; still frames keep showing under it until the first frame.
    /// Returns false so the still frame loads too (touches go through adb either way).
    private func startAndroidStream(_ device: PhoneDevice) -> Bool {
        guard screen.isOnScreen else { return false }
        if androidStream?.id == device.id { return true }
        stopLive()
        let id = device.id
        Task { [weak self] in
            guard let self, let target = try? await self.service.androidStreamTarget(id), self.deviceID == id, self.androidStream == nil else { return }
            let stream = AndroidScreenStream(adb: target.adb, serial: target.serial)
            stream.onSample = { [weak self] sample in self?.screen.show(sample: sample) }
            stream.onError = { [weak self] error in
                self?.show(error)
                self?.screen.endVideo()
            }
            self.androidStream = (id, stream)
            stream.start()
        }
        return false
    }
}
