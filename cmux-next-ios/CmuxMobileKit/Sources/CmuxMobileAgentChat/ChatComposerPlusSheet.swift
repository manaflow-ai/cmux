#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// What a pick in the composer's + sheet asks for once the sheet is gone (a picker can't be presented
/// over a sheet that is still going away).
enum ComposerPlusAction: Equatable {
    case camera, photos, files
    case command(String)
}

/// The composer's + under the Prompt brand (Developer > Switches > Design System): a short sheet in
/// place of the system menu, as the Claude and ChatGPT apps open theirs. Three tiles for what goes
/// into the message (Camera, Photos, Files), then the chat's own switches (Plan Mode, Permission
/// Mode) and its slash commands, set in mono as they are typed. Same actions as the menu.
struct ComposerPlusSheet: View {
    let store: AgentChatStore
    let commands: [ACPAvailableCommand]
    let cameraAvailable: Bool
    let pick: (ComposerPlusAction) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CmuxBrand.Space.xl) {
                HStack(spacing: CmuxBrand.Space.s) {
                    tile("Camera", symbol: "camera", enabled: cameraAvailable, id: "camera") { choose(.camera) }
                    tile("Photos", symbol: "photo.on.rectangle", id: "photos") { choose(.photos) }
                    tile("Files", symbol: "paperclip", id: "files") { choose(.files) }
                }
                if store.planModeSwitch != nil || !store.modes.isEmpty {
                    VStack(spacing: 0) {
                        if let plan = store.planModeSwitch {
                            Toggle(isOn: Binding(
                                get: { plan.isOn(currentModeID: store.currentModeID) },
                                set: { store.setMode(plan.mode(on: $0)) }
                            )) {
                                rowLabel("Plan Mode", symbol: "checklist")
                            }
                            .tint(CmuxBrand.Palette.signal.color)
                            .padding(.vertical, CmuxBrand.Space.s)
                            .accessibilityIdentifier("agentChat.plus.planMode")
                        }
                        if !store.modes.isEmpty {
                            if store.planModeSwitch != nil { Divider().overlay(CmuxBrand.Palette.seam.color) }
                            Menu {
                                Picker("Permission mode", selection: Binding(
                                    get: { store.currentModeID ?? "" },
                                    set: { store.setMode($0) }
                                )) {
                                    ForEach(store.modes) { Text($0.name).tag($0.id) }
                                }
                                .pickerStyle(.inline)
                            } label: {
                                HStack {
                                    rowLabel("Permission Mode", symbol: "lock.shield")
                                    Spacer(minLength: CmuxBrand.Space.s)
                                    Text(store.modes.first { $0.id == store.currentModeID }?.name ?? "")
                                        .font(CmuxBrand.Typeface.machine)
                                        .foregroundStyle(CmuxBrand.Palette.ink2.color)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.footnote)
                                        .foregroundStyle(CmuxBrand.Palette.ink3.color)
                                }
                                .padding(.vertical, CmuxBrand.Space.m)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("agentChat.plus.permissionMode")
                        }
                    }
                    .padding(.horizontal, CmuxBrand.Space.l)
                    .background(CmuxBrand.Palette.raised.color, in: .rect(cornerRadius: CmuxBrand.Radius.tile, style: .continuous))
                }
                if !commands.isEmpty {
                    VStack(alignment: .leading, spacing: CmuxBrand.Space.s) {
                        Text("Commands")
                            .textCase(.uppercase)
                            .font(CmuxBrand.Typeface.label)
                            .tracking(CmuxBrand.Typeface.labelTracking)
                            .foregroundStyle(CmuxBrand.Palette.ink2.color)
                            .accessibilityAddTraits(.isHeader)
                        VStack(spacing: 0) {
                            ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                                if index > 0 { Divider().overlay(CmuxBrand.Palette.seam.color) }
                                Button { choose(.command(command.name)) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: "/\(command.name)")
                                            .font(CmuxBrand.Typeface.machine.weight(.medium))
                                            .foregroundStyle(CmuxBrand.Palette.ink.color)
                                        if !command.description.isEmpty {
                                            Text(command.description)
                                                .font(CmuxBrand.Typeface.line)
                                                .foregroundStyle(CmuxBrand.Palette.ink2.color)
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, CmuxBrand.Space.m)
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.cmuxPressFill)
                            }
                        }
                        .padding(.horizontal, CmuxBrand.Space.l)
                        .background(CmuxBrand.Palette.raised.color, in: .rect(cornerRadius: CmuxBrand.Radius.tile, style: .continuous))
                    }
                }
            }
            .padding(.horizontal, CmuxBrand.Space.margin)
            .padding(.top, CmuxBrand.Space.xl)
            .padding(.bottom, CmuxBrand.Space.l)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents(detents)
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("agentChat.plus.sheet")
    }

    /// Just tall enough for the tiles and the switches; the commands open it further.
    private var detents: Set<PresentationDetent> {
        let switches = (store.planModeSwitch != nil ? 1 : 0) + (store.modes.isEmpty ? 0 : 1)
        let base: CGFloat = 170 + CGFloat(switches) * 52
        return commands.isEmpty ? [.height(base)] : [.height(base + 140), .large]
    }

    private func choose(_ action: ComposerPlusAction) {
        pick(action)
        dismiss()
    }

    private func rowLabel(_ title: LocalizedStringKey, symbol: String) -> some View {
        Label {
            Text(title).font(CmuxBrand.Typeface.body).foregroundStyle(CmuxBrand.Palette.ink.color)
        } icon: {
            Image(systemName: symbol)
                .symbolRenderingMode(CmuxBrand.Icon.rendering)
                .foregroundStyle(CmuxBrand.Palette.ink.color)
        }
    }

    private func tile(_ title: LocalizedStringKey, symbol: String, enabled: Bool = true, id: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: CmuxBrand.Space.s) {
                Image(systemName: symbol)
                    .font(.system(size: CmuxBrand.Icon.tileSymbolSize, weight: CmuxBrand.Icon.weight))
                    .symbolRenderingMode(CmuxBrand.Icon.rendering)
                Text(title).font(CmuxBrand.Typeface.tile)
            }
            .foregroundStyle(enabled ? CmuxBrand.Palette.ink.color : CmuxBrand.Palette.ink3.color)
            .frame(maxWidth: .infinity, minHeight: 84)
            .background(CmuxBrand.Palette.raised.color, in: .rect(cornerRadius: CmuxBrand.Radius.tile, style: .continuous))
            .contentShape(.rect(cornerRadius: CmuxBrand.Radius.tile, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(!enabled)
        .accessibilityHint(enabled ? "" : String(localized: "No camera on this device"))
        .accessibilityIdentifier("agentChat.plus.\(id)")
    }
}
#endif

#if os(iOS)
/// The Prompt brand's chevron at the start of the composer: the cmux mark as a shell prompt, in cmux
/// Blue, its cap height the body text's.
struct ComposerPromptChevron: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    static func height(for font: UIFont) -> CGFloat { font.capHeight.rounded(.up) }

    var body: some View {
        let _ = typeSize
        let height = Self.height(for: .preferredFont(forTextStyle: .body))
        CmuxPromptChevron()
            .fill(CmuxBrand.Palette.signal.color)
            .frame(width: height * 88 / 126, height: height)
            .padding(.trailing, (height * 0.7).rounded())
            .accessibilityHidden(true)
    }
}
#endif
