#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileModel
import Combine
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Developer → Switches (DEBUG and Demo builds): every catalog switch (``DevSwitches/all``)
/// with a picker, and any other stored `devswitch.` value with a reset. A pick applies at once: feature
/// code reads `devswitch.<name>` through `@AppStorage`. The page follows changes made while it is
/// open (the `cmux-dev://switch` link, `scripts/switch.sh`).
struct DevSwitchesPage: View {
    @State private var others: [(name: String, value: String)] = []

    var body: some View {
        List {
            Section {
                // The onboarding.ondeviceLinux experiment is offered only before a Mac is paired; a paired
                // phone (every review.sh build) opens it here, at the top of the page.
                Button {
                    OnDeviceLinuxLauncher.shared.open()
                } label: {
                    SettingsLabel(verbatim: "Open Linux on This iPhone", symbol: "terminal")
                }
                .accessibilityIdentifier("settings.devswitch.openOndeviceLinux")
            }
            Section {
                ForEach(DevSwitches.all) { entry in
                    DevSwitchRow(entry: entry)
                }
            } footer: {
                Text(verbatim: "Applies at once. From the Mac: cmux-next-ios/scripts/switch.sh set NAME VALUE --tag TAG, or open cmux-dev://switch?name=NAME&value=VALUE.")
            }
            if !others.isEmpty {
                Section {
                    ForEach(others, id: \.name) { other in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: other.name).font(theme.type.rowTitle.monospaced())
                                Text(verbatim: other.value).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                            }
                            Spacer()
                            Button {
                                DevSwitches.apply(.reset(name: other.name))
                            } label: {
                                Text(verbatim: "Reset")
                            }
                        }
                        .accessibilityIdentifier("settings.devswitch.other.\(other.name)")
                    }
                } header: {
                    Text(verbatim: "Not in the catalog")
                }
            }
            Section {
                // Every spinner style side by side and in the app's places; the Spinner switch picks the app's.
                NavigationLink {
                    SpinnerLab().navigationTitle(Text(verbatim: "Spinner Lab"))
                } label: {
                    SettingsLabel(verbatim: "Spinner Lab", symbol: "circle.dotted")
                }
                .accessibilityIdentifier("settings.devswitch.spinnerLab")
            }
            Section {
                Button(role: .destructive) {
                    DevSwitches.apply(.resetAll)
                } label: {
                    SettingsLabel(verbatim: "Reset All to Defaults", symbol: "arrow.uturn.backward")
                }
                .accessibilityIdentifier("settings.devswitch.resetAll")
            }
        }
        .settingsPage("Switches")
        .onAppear(perform: refresh)
        // Posted on the writer's thread; the page reads it on the main thread.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
    }

    private func refresh() {
        let now = DevSwitches.uncataloged(in: .standard)
        if now.map(\.name) != others.map(\.name) || now.map(\.value) != others.map(\.value) { others = now }
    }
}

/// One catalog switch: its title, its name and a menu of its values; the default is marked.
private struct DevSwitchRow: View {
    let entry: DevSwitch
    @AppStorage private var stored: String
    @Environment(\.dynamicTypeSize) private var typeSize

    init(entry: DevSwitch) {
        self.entry = entry
        _stored = AppStorage(wrappedValue: "", entry.key)
    }

    var body: some View {
        // At accessibility sizes a Menu with its own label: the system picker's value wrapped
        // past its row there and ran into the next one, and cut the title short.
        if typeSize.isAccessibilitySize {
            Menu {
                Picker(selection: selection) { options } label: { EmptyView() }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    UnbrokenText(entry.title).foregroundStyle(theme.colors.label)
                    Text(verbatim: entry.name).font(theme.type.meta.monospaced()).foregroundStyle(theme.colors.label3)
                    HStack(spacing: 6) {
                        Text(verbatim: valueTitle(current))
                        Image(systemName: "chevron.up.chevron.down").imageScale(.small).accessibilityHidden(true)
                    }
                    .font(theme.type.rowTitle)
                    .foregroundStyle(theme.colors.label2)
                }
                // A Menu label centers wrapped lines; the page's rows start them at the leading edge.
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .accessibilityIdentifier("settings.devswitch.\(entry.name)")
            .accessibilityValue(Text(verbatim: entry.label(of: current)))
        } else {
            picker
        }
    }

    private var current: String { entry.allows(stored) ? stored : entry.defaultValue }

    private var selection: Binding<String> {
        Binding(get: { current }, set: { value in
            // The default is no stored value, so `reset` and picking the default agree.
            if value == entry.defaultValue { UserDefaults.standard.removeObject(forKey: entry.key) } else { stored = value }
        })
    }

    private func valueTitle(_ value: String) -> String {
        let label = entry.label(of: value)
        return value == entry.defaultValue ? "\(label) (default)" : label
    }

    @ViewBuilder private var options: some View {
        ForEach(entry.options) { option in
            Text(verbatim: valueTitle(option.value)).tag(option.value)
        }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: entry.title).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
            Text(verbatim: entry.name).font(theme.type.meta.monospaced()).foregroundStyle(theme.colors.label3)
        }
    }

    private var picker: some View {
        Picker(selection: selection) {
            options
        } label: {
            title
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("settings.devswitch.\(entry.name)")
        .accessibilityValue(Text(verbatim: entry.label(of: current)))
    }
}
#endif
