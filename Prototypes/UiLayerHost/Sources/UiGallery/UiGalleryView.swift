import AppKit
import SwiftUI

// The gallery window: a sidebar of every screen and panel in each of its named states, by host, and a detail pane
// with the size preset, the look and what the state opened. The state itself draws in its own real windows (the
// module's playground, the same one the app's Debug menu opens), lined up to the right of this one.

struct UiGalleryView: View {
    @Bindable var model: UiGalleryModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(model.sections) { section in
                    Section(section.name) {
                        ForEach(section.entries, id: \.id) { entry in
                            row(entry).tag(Optional(entry.id))
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            detail
        }
        .frame(minWidth: 620, minHeight: 460)
    }

    @ViewBuilder private func row(_ entry: UiGalleryEntry) -> some View {
        if let variant = entry.variant {
            Text(variant)
                .padding(.leading, 14)
                .foregroundStyle(.secondary)
        } else {
            Text(entry.scene)
        }
    }

    @ViewBuilder private var detail: some View {
        if let entry = model.selected {
            Form {
                Section {
                    LabeledContent("State", value: entry.id)
                    LabeledContent("Module", value: entry.module)
                    LabeledContent("Single-host build", value: entry.product)
                    if let ms = model.openMs {
                        LabeledContent("Opened in", value: "\(Int(ms)) ms")
                    }
                    LabeledContent("Windows", value: model.openedTitles.isEmpty ? "none"
                        : model.openedTitles.joined(separator: ", "))
                }
                Section("Window") {
                    Picker("Size", selection: $model.size) {
                        ForEach(UiGallerySize.presets) { preset in
                            Text(preset == .natural ? preset.label : "\(preset.label) · \(preset.width)×\(preset.height)")
                                .tag(preset)
                        }
                        if !UiGallerySize.presets.contains(model.size) {
                            Text(model.size.label).tag(model.size)
                        }
                    }
                    Picker("Look", selection: $model.look) {
                        ForEach(UiGalleryLook.allCases) { look in Text(look.rawValue.capitalized).tag(look) }
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    HStack {
                        Button("Reopen") { model.openSelection() }
                            .keyboardShortcut("r", modifiers: .command)
                        Button("Save PNG") { model.shootSelection() }
                            .keyboardShortcut("s", modifiers: .command)
                        Button("Copy Command") { model.copyCommand() }
                            .keyboardShortcut("c", modifiers: [.command, .shift])
                    }
                    if !model.status.isEmpty {
                        Text(model.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(entry.id)
            .navigationSubtitle("\(model.stateCount) states · no daemon, network or app build")
        } else {
            Text("Pick a state").foregroundStyle(.secondary)
        }
    }
}
