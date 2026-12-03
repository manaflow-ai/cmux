import CmuxAndroidEmulator
import SwiftUI

/// The full Android Emulator pane: device picker, live screen, and navigation toolbar.
public struct AndroidEmulatorPaneView: View {
    let coordinator: AndroidEmulatorPaneCoordinator
    let backgroundColor: Color
    let allowsPointerInput: Bool
    let onRequestPanelFocus: () -> Void

    public init(
        coordinator: AndroidEmulatorPaneCoordinator,
        backgroundColor: Color,
        allowsPointerInput: Bool = true,
        onRequestPanelFocus: @escaping () -> Void = {}
    ) {
        self.coordinator = coordinator
        self.backgroundColor = backgroundColor
        self.allowsPointerInput = allowsPointerInput
        self.onRequestPanelFocus = onRequestPanelFocus
    }

    public var body: some View {
        ZStack {
            backgroundColor
            switch coordinator.status {
            case .streaming:
                streaming
            case .choosingDevice:
                AndroidEmulatorDevicePicker(coordinator: coordinator)
            case let .launching(name):
                progress(String(localized: "androidEmulator.status.launching", defaultValue: "Starting \(name)…", bundle: .main))
            case let .booting(name):
                progress(String(localized: "androidEmulator.status.booting", defaultValue: "Waiting for \(name) to boot…", bundle: .main))
            case let .failed(message):
                failure(message)
            }
        }
    }

    private var streaming: some View {
        VStack(spacing: 8) {
            AndroidEmulatorScreenView(
                coordinator: coordinator,
                allowsPointerInput: allowsPointerInput,
                onRequestPanelFocus: onRequestPanelFocus
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 12)
            AndroidEmulatorToolbar(coordinator: coordinator)
                .padding(.bottom, 8)
        }
    }

    private func progress(_ text: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(text)
                .foregroundStyle(.secondary)
            Button(String(localized: "androidEmulator.action.cancel", defaultValue: "Cancel", bundle: .main)) {
                coordinator.stop()
            }
        }
        .padding()
    }

    private func failure(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.callout.monospaced())
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 480)
            HStack {
                if let avd = coordinator.preferredAVDID {
                    Button(String(localized: "androidEmulator.action.retry", defaultValue: "Retry", bundle: .main)) {
                        coordinator.start(avdID: avd)
                    }
                }
                Button(String(localized: "androidEmulator.action.chooseDevice", defaultValue: "Choose Device", bundle: .main)) {
                    coordinator.stop()
                }
            }
        }
        .padding()
    }
}

struct AndroidEmulatorToolbar: View {
    let coordinator: AndroidEmulatorPaneCoordinator

    var body: some View {
        HStack(spacing: 4) {
            button("chevron.backward", String(localized: "androidEmulator.key.back", defaultValue: "Back", bundle: .main), .back)
            button("circle", String(localized: "androidEmulator.key.home", defaultValue: "Home", bundle: .main), .home)
            button("square", String(localized: "androidEmulator.key.recents", defaultValue: "Recent Apps", bundle: .main), .recents)
            Divider().frame(height: 16)
            button("speaker.minus", String(localized: "androidEmulator.key.volumeDown", defaultValue: "Volume Down", bundle: .main), .volumeDown)
            button("speaker.plus", String(localized: "androidEmulator.key.volumeUp", defaultValue: "Volume Up", bundle: .main), .volumeUp)
            button("power", String(localized: "androidEmulator.key.power", defaultValue: "Power", bundle: .main), .power)
            Divider().frame(height: 16)
            Text(verbatim: "\(coordinator.displayName) · \(coordinator.framesPerSecond) fps")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .textSelection(.enabled)
            Button {
                coordinator.stop()
            } label: {
                Image(systemName: "stop.circle")
            }
            .buttonStyle(.borderless)
            .help(stopLabel)
            .accessibilityLabel(stopLabel)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.5), in: Capsule())
    }

    private var stopLabel: String {
        coordinator.ownsEmulator
            ? String(localized: "androidEmulator.action.shutDown", defaultValue: "Shut Down Emulator", bundle: .main)
            : String(localized: "androidEmulator.action.detach", defaultValue: "Detach from Emulator", bundle: .main)
    }

    private func button(_ symbol: String, _ label: String, _ key: AndroidEmulatorKey) -> some View {
        Button {
            // Through the ordered input pump, so it never overtakes buffered typing or drags.
            coordinator.pressFromKeyboard(key)
        } label: {
            Image(systemName: symbol)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct AndroidEmulatorDevicePicker: View {
    let coordinator: AndroidEmulatorPaneCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "candybarphone")
                    .font(.title2)
                Text(String(localized: "androidEmulator.picker.title", defaultValue: "Android Emulator", bundle: .main))
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    coordinator.refreshDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "androidEmulator.picker.refresh", defaultValue: "Refresh", bundle: .main))
            }

            if !coordinator.runningEmulators.isEmpty {
                section(String(localized: "androidEmulator.picker.running", defaultValue: "Running", bundle: .main)) {
                    ForEach(coordinator.runningEmulators) { running in
                        row(title: running.avdName, detail: running.adbSerial, action: String(localized: "androidEmulator.picker.attach", defaultValue: "Attach", bundle: .main)) {
                            coordinator.attach(to: running)
                        }
                    }
                }
            }

            section(String(localized: "androidEmulator.picker.devices", defaultValue: "Virtual Devices", bundle: .main)) {
                if coordinator.availableDevices.isEmpty {
                    Text(String(localized: "androidEmulator.picker.empty", defaultValue: "No Android Virtual Devices found. Create one in Android Studio's Device Manager.", bundle: .main))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(coordinator.availableDevices) { device in
                        let detail = device.apiLevel.map {
                            String(localized: "androidEmulator.picker.apiLevel", defaultValue: "API \($0)", bundle: .main)
                        } ?? device.id
                        row(title: device.displayName, detail: detail, action: String(localized: "androidEmulator.picker.boot", defaultValue: "Boot", bundle: .main)) {
                            coordinator.start(avdID: device.id)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: 360)
        .padding(20)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
    }

    private func row(title: String, detail: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action, action: perform)
        }
        .padding(8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
