#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// Customize Keys: the key row's keys on this phone. Drag to reorder, swipe
/// or tap ⊖ to remove, add keys from the catalog or make a custom key, and
/// Reset to Default. The Mac's Settings → Keyboard Shortcuts, for the
/// phone's key row: keystrokes are written as the Mac's shortcuts are
/// (`ctrl+a`, `esc`).
struct KeyBarCustomizeSheet: View {
    @Bindable var store: KeyBarLayoutStore
    @Environment(\.dismiss) private var dismiss
    @State private var editing: KeyBarCustomKey?
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.layout.keys.isEmpty {
                        Text("No keys. Add keys below, or reset to the default row.", bundle: .module)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("keyBar.customize.empty")
                    }
                    ForEach(store.layout.keys, id: \.identifier) { key in
                        row(key)
                    }
                    .onMove { offsets, destination in
                        store.update { $0.move(fromOffsets: offsets, toOffset: destination) }
                    }
                    .onDelete { offsets in
                        store.update { $0.remove(atOffsets: offsets) }
                    }
                } header: {
                    Text("In the Row", bundle: .module)
                } footer: {
                    Text("Drag to reorder. The row keeps these keys on this \(CmuxMobileDevice.name) only.", bundle: .module)
                }

                Section {
                    Button {
                        editing = KeyBarCustomKey(title: "", kind: .text, value: "")
                    } label: {
                        Label(String(localized: "New Custom Key", bundle: .module), systemImage: "plus.circle")
                    }
                    .accessibilityIdentifier("keyBar.customize.newCustom")
                } footer: {
                    Text("A custom key types text, or sends keystrokes written like ctrl+a, esc or f5.", bundle: .module)
                }

                ForEach(KeyBarCatalogSection.allCases) { section in
                    let available = store.layout.available(section)
                    if !available.isEmpty {
                        Section(section.title) {
                            ForEach(available, id: \.identifier) { key in
                                Button {
                                    store.update { $0.add(key) }
                                } label: {
                                    HStack {
                                        Image(systemName: "plus.circle.fill")
                                            .foregroundStyle(Color.green)
                                            .accessibilityHidden(true)
                                        KeyBarKeyName(key: key)
                                    }
                                }
                                .tint(.primary)
                                .accessibilityLabel(String(localized: "Add \(key.accessibilityLabel)", bundle: .module))
                                .accessibilityIdentifier("keyBar.customize.add.\(key.identifier)")
                            }
                        }
                    }
                }

                Section {
                    Button(String(localized: "Reset to Default", bundle: .module), role: .destructive) { confirmReset = true }
                        .disabled(store.layout.isStandard)
                        .accessibilityIdentifier("keyBar.customize.reset")
                }
            }
            .environment(\.editMode, .constant(.active))
            .accessibilityIdentifier("keyBar.customize.list")
            .navigationTitle(Text("Customize Keys", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", bundle: .module)) { dismiss() }
                        .accessibilityIdentifier("keyBar.customize.done")
                }
            }
            .confirmationDialog(String(localized: "Reset the key row to its default keys?", bundle: .module), isPresented: $confirmReset, titleVisibility: .visible) {
                Button(String(localized: "Reset to Default", bundle: .module), role: .destructive) { store.reset() }
                    .accessibilityIdentifier("keyBar.customize.reset.confirm")
            } message: {
                Text("Your custom keys are removed.", bundle: .module)
            }
            .sheet(item: $editing) { key in
                KeyBarCustomKeyEditor(key: key) { saved in
                    store.update { $0.add(.custom(saved)) }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ key: KeyBarKey) -> some View {
        let name = KeyBarKeyName(key: key)
        if case .custom(let custom) = key {
            Button { editing = custom } label: { name }
                .tint(.primary)
                .accessibilityIdentifier("keyBar.customize.row.\(key.identifier)")
        } else {
            name.accessibilityIdentifier("keyBar.customize.row.\(key.identifier)")
        }
    }
}

/// A key's cap and its name, as a list row shows it.
struct KeyBarKeyName: View {
    let key: KeyBarKey

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let symbol = key.symbolName {
                    Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                } else {
                    Text(key.label).font(.system(size: 14, weight: .medium)).lineLimit(1)
                }
            }
            .padding(.horizontal, 6)
            .frame(minWidth: TerminalDockMetrics.minKeyWidth, minHeight: TerminalDockMetrics.keyRowHeight)
            .background(.fill.tertiary, in: .rect(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(key.accessibilityLabel)
                if case .custom(let custom) = key {
                    Text(custom.value)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        // One element per row: its name (and a custom key's text), not each line.
        .accessibilityElement(children: .combine)
    }
}

/// New Custom Key / Edit Key: a title, then text to type or keystrokes to send.
struct KeyBarCustomKeyEditor: View {
    @State var key: KeyBarCustomKey
    let save: (KeyBarCustomKey) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "Label", bundle: .module), text: $key.title)
                        .accessibilityIdentifier("keyBar.custom.title")
                } footer: {
                    Text("What the key shows in the row. Keep it short.", bundle: .module)
                }
                Section {
                    Picker(String(localized: "Sends", bundle: .module), selection: $key.kind) {
                        Text("Text", bundle: .module).tag(KeyBarCustomKey.Kind.text)
                        Text("Keystrokes", bundle: .module).tag(KeyBarCustomKey.Kind.keys)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("keyBar.custom.kind")
                    TextField(key.kind == .text ? String(localized: "Text to type", bundle: .module) : "ctrl+a, esc, f5", text: $key.value, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("keyBar.custom.value")
                    if key.kind == .text {
                        Toggle(String(localized: "Press Return After", bundle: .module), isOn: $key.pressesReturn)
                            .accessibilityIdentifier("keyBar.custom.return")
                    }
                } footer: {
                    // A problem shows once the person has typed something.
                    if let problem = key.problem, !key.title.isEmpty || !key.value.isEmpty {
                        Text(problem.message)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("keyBar.custom.problem")
                    } else if key.kind == .keys {
                        Text("Keystrokes are written as on the Mac: ctrl+a, alt+left, esc, f5. Separate several with spaces, as in ctrl+b c.", bundle: .module)
                    } else {
                        Text("The key types this text into the terminal.", bundle: .module)
                    }
                }
            }
            .navigationTitle(key.title.isEmpty ? String(localized: "New Custom Key", bundle: .module) : key.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", bundle: .module)) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Save", bundle: .module)) {
                        save(key)
                        dismiss()
                    }
                    .disabled(key.problem != nil)
                    .accessibilityIdentifier("keyBar.custom.save")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

extension KeyBarCustomKeyProblem {
    var message: String {
        switch self {
        case .noTitle: String(localized: "Give the key a label.", bundle: .module)
        case .noText: String(localized: "Enter the text the key types.", bundle: .module)
        case .keys(.empty): String(localized: "Enter the keystrokes to send.", bundle: .module)
        case .keys(.tooMany): String(localized: "A key sends at most \(KeyBarStroke.maxStrokes) keystrokes.", bundle: .module)
        case .keys(.unknownKey(let name)): String(localized: "Unknown key “\(name)”.", bundle: .module)
        case .keys(.unknownModifier(let name)): String(localized: "Unknown modifier “\(name)”. Use ctrl, alt, shift or cmd.", bundle: .module)
        }
    }
}
#endif
