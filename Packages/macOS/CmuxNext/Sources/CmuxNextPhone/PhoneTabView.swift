public import AppKit
import ImageIO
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
    let shotButton = NSButton()
    let recordButton = NSButton()
    let sendButton = NSButton()
    let notesField = NSTextField()
    let screen = PhoneScreenView(frame: .zero)
    /// The simulator streaming into ``screen`` now, if any.
    private var liveUDID: String?
    /// This tab's watch of that simulator's frames.
    private var liveWatch: SimulatorKitHID.ScreenWatch?
    /// The Android phone streaming into ``screen`` now, if any.
    private var androidStream: (id: PhoneDeviceID, stream: AndroidScreenStream)?
    /// Where and when a touch on a still frame began (sent as one tap or swipe when it ends).
    private var stillTouch: (point: CGPoint, time: ContinuousClock.Instant)?
    private struct PickerItem: Equatable {
        let id: String
        let title: String
    }

    private struct PickerKey: Equatable {
        let items: [PickerItem]
    }

    let status = NSTextField(labelWithString: "")
    private var observation: Task<Void, Never>?
    private var frameLoad: Task<Void, Never>?
    private var appliedPickerKey: PickerKey?
    private(set) var pickerRebuildCount = 0
    private(set) var controlWriteCount = 0

    /// - Parameter device: the phone to show first; nil picks the service's default.
    public init(service: PhoneService, device: PhoneDeviceID?) {
        self.service = service
        deviceID = device
        super.init(frame: .zero)
        notesField.focusRingType = .none
        build()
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
        observation?.cancel()
        frameLoad?.cancel()
        stopLive()
        screen.close()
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
        let items = service.devices.map { device in
            PickerItem(
                id: device.id.description,
                title: "\(device.name) · \(device.osVersion)" + (device.mode == .device ? " · \(PhoneStrings.realDevice)" : "")
            )
        }
        let pickerKey = PickerKey(items: items)
        let expectedCount = items.isEmpty ? 1 : items.count
        let pickerAligned = appliedPickerKey == pickerKey && picker.numberOfItems == expectedCount
            && picker.isEnabled == !items.isEmpty
        if !pickerAligned {
            picker.removeAllItems()
            if items.isEmpty {
                picker.addItem(withTitle: PhoneStrings.noPhones)
                picker.isEnabled = false
            } else {
                picker.isEnabled = true
                for item in items {
                    picker.addItem(withTitle: item.title)
                    picker.lastItem?.representedObject = item.id
                }
            }
            appliedPickerKey = pickerKey
            pickerRebuildCount += 1
        }
        if !items.isEmpty, let deviceID, let index = service.devices.firstIndex(where: { $0.id == deviceID }),
           picker.indexOfSelectedItem != index {
            picker.selectItem(at: index)
        }
        let caps = selected.map(service.capabilities) ?? []
        let ready = selected?.state.isReady == true
        let bootHidden = !caps.contains(.boot) || ready
        if bootButton.isHidden != bootHidden { bootButton.isHidden = bootHidden; controlWriteCount += 1 }
        let shotEnabled = ready && caps.contains(.screenshot)
        if shotButton.isEnabled != shotEnabled { shotButton.isEnabled = shotEnabled; controlWriteCount += 1 }
        let recording = service.recording != nil
        let recordTitle = recording ? PhoneStrings.stop : PhoneStrings.record
        if recordButton.title != recordTitle { recordButton.title = recordTitle; controlWriteCount += 1 }
        let recordEnabled = (ready && caps.contains(.recordVideo)) || recording
        if recordButton.isEnabled != recordEnabled { recordButton.isEnabled = recordEnabled; controlWriteCount += 1 }
        if sendButton.isEnabled != recording { sendButton.isEnabled = recording; controlWriteCount += 1 }
        if notesField.isHidden != !recording { notesField.isHidden = !recording; controlWriteCount += 1 }
        let nextStatus: String? = if recording { PhoneStrings.recordingHint }
            else if selected?.state == .shutdown { PhoneStrings.shutDownHint }
            else if ready, !caps.contains(.touch) { PhoneStrings.stillFrameHint }
            else { nil }
        if let nextStatus, status.stringValue != nextStatus {
            status.stringValue = nextStatus
            controlWriteCount += 1
        }
    }

    func reloadFrame() {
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
                let decoded = try await Self.readFrame(url)
                guard !Task.isCancelled, let decoded else { return }
                self?.screen.show(image: NSImage(cgImage: decoded, size: .zero))
            } catch {
                self?.show(error)
            }
        }
    }

    @concurrent nonisolated private static func readFrame(_ url: URL) async throws -> CGImage? {
        let data = try Data(contentsOf: url)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func show(_ error: any Error) {
        status.stringValue = (error as? PhoneError)?.description ?? error.localizedDescription
    }

    public func select(_ id: PhoneDeviceID) {
        if id != deviceID { stopLive() }
        deviceID = id
        syncControls()
        reloadFrame()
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
                do { try live.touchNow(phase, x: point.x, y: point.y, udid: udid) } catch { self.show(error) }
                return
            }
            self.stillFrameTouch(phase, point)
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
        guard device.mode == .simulator, screen.isOnScreen, let live = service.live else { return false }
        if liveUDID == device.id.raw { return true }
        stopLive()
        do {
            liveWatch = try live.startScreen(device.id.raw) { [weak self] surface in self?.screen.show(surface: surface) }
            liveUDID = device.id.raw
            return true
        } catch {
            show(error)
            return false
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
