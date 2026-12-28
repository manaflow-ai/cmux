#if os(iOS)
import CmuxAgentBrands
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import CmuxSpinner
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// The inline task composer's menus (`InlineTaskComposer`), each its own view of plain values and a
/// kept actions object, so the composer's runs (each letter typed, a Mac's update of its
/// workspaces) leave an open menu as it is: a menu rebuilt while open moves its rows under the finger
/// and drops the tap (Aziz, 2026-12-18: menus make him "chase" their options; cmux-next-ios/CLAUDE.md,
/// "Menus that hold still").

/// What the composer's menus do: one instance for the composer's life (its `@State`), its closures
/// set again on each run of the composer (`MenuActions`).
@MainActor final class InlineComposerMenuActions {
    let photos = MenuActions<Void>()
    let camera = MenuActions<Void>()
    let files = MenuActions<Void>()
    let paste = MenuActions<Void>()
    /// An agent picked, with its model (nil: the agent's own start model).
    let pick = MenuActions<(harness: AgentHarnessChoice, model: String?)>()
    let effort = MenuActions<String>()
    let chooseMac = MenuActions<String>()
    let chooseFolder = MenuActions<String>()
    let browse = MenuActions<Void>()
    /// The bottom row's menus' build counters' prefix (DEBUG, `MenuBuildProbe`): one composer's, so a
    /// test counts its own.
    var probe = "inline"
}

// MARK: The bottom row: attach, model, effort

/// What the card's bottom-row menus show: none of it changes as the draft's text does.
struct InlineComposerMenusModel: Equatable {
    enum Agents: Equatable {
        case idle, loading
        case failed(String)
        case loaded([AgentHarnessChoice])
    }

    struct Effort: Equatable {
        var levels: [AgentSettingChoice]
        var current: String
        /// The model's own level, marked "(Default)".
        var defaultLevel: String?
        var title: String
    }

    var agents: Agents
    var sending: Bool
    var photosFull: Bool
    var filesFull: Bool
    var pasteboardHasImages: Bool
    var attachmentSummary: String
    /// The model chip's words ("Opus 5.5") and its agent's mark.
    var chipTitle: String
    var family: String?
    var shownHarnessID: String?
    var shownModelID: String?
    /// Each agent's start model's name: its row's subtitle.
    var startModels: [String: String]
    var effort: Effort?

    /// One reading, in an object `Kept` hands out again while the readings are equal.
    final class Reading: Sendable {
        let model: InlineComposerMenusModel
        init(_ model: InlineComposerMenusModel) { self.model = model }
    }

    /// The last reading, kept for the composer's life (its `@State`). SwiftUI does not always ask a view's
    /// `==`: it can compare the fields' bytes instead, and a model worked out again for each letter typed
    /// holds new arrays, dictionaries and strings, whose bytes differ though the values are equal. The
    /// menus were then built again on every letter. An equal reading here is the same object.
    @MainActor final class Kept {
        private var last: Reading?

        func reading(_ model: InlineComposerMenusModel) -> Reading {
            if let last, last.model == model { return last }
            let reading = Reading(model)
            last = reading
            return reading
        }
    }
}

/// The attach menu, the model chip and the effort chip, in the card's bottom row.
struct InlineComposerMenus: View, Equatable {
    /// Kept objects only, so the fields' bytes are the same from one letter to the next
    /// (`InlineComposerMenusModel.Kept`).
    let reading: InlineComposerMenusModel.Reading
    /// The composer's one actions object (the same instance on every run).
    let actions: InlineComposerMenuActions

    private var model: InlineComposerMenusModel { reading.model }
    private var probe: String { actions.probe }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.actions === rhs.actions && (lhs.reading === rhs.reading || lhs.reading.model == rhs.reading.model)
    }

    var body: some View {
        HStack(spacing: 2) {
            attachMenu
            agentMenu
            effortMenu
        }
    }

    /// Attach: photos (library or the clipboard's) and files, sent with the first message.
    private var attachMenu: some View {
        Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("\(probe).attach")
            #endif
            Button("Photos & Videos", systemImage: "photo.on.rectangle") { actions.photos() }
                .disabled(model.photosFull && model.filesFull)
                .accessibilityIdentifier("workspaces.inlineComposer.attach.photos")
            if CameraPicker.isAvailable {
                Button("Camera", systemImage: "camera") { actions.camera() }
                    .disabled(model.photosFull)
                    .accessibilityIdentifier("workspaces.inlineComposer.attach.camera")
            } else {
                // Simulators and devices without a camera: say why instead of failing on tap.
                Button {} label: {
                    Label("Camera", systemImage: "camera")
                    Text("No camera on this device")
                }
                .disabled(true)
                .accessibilityIdentifier("workspaces.inlineComposer.attach.camera")
            }
            Button("Files", systemImage: "folder") { actions.files() }
                .disabled(model.filesFull)
                .accessibilityIdentifier("workspaces.inlineComposer.attach.files")
            if model.pasteboardHasImages {
                Button("Paste Image", systemImage: "doc.on.clipboard") { actions.paste() }
                    .disabled(model.photosFull)
                    .accessibilityIdentifier("workspaces.inlineComposer.attach.paste")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(theme.colors.label2.color)
                .frame(width: InlineTaskComposer.target, height: InlineTaskComposer.target)
                .contentShape(.rect)
        }
        .menuOrder(.fixed)
        .disabled(model.sending)
        .accessibilityLabel("Attach")
        .accessibilityValue(model.attachmentSummary)
        .accessibilityIdentifier("workspaces.inlineComposer.attach")
    }

    /// The model the task runs, named as the Mac's model chip names it ("Opus 5.5"), with its
    /// agent's mark; a tap opens each agent's models. No capsule and no arrow: a menu row's own
    /// press highlight says it opens (Aziz, 2026-12-15).
    private var agentMenu: some View {
        Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("\(probe).agent")
            #endif
            switch model.agents {
            case .loaded(let harnesses) where !harnesses.isEmpty:
                ForEach(harnesses) { harness in
                    harnessMenuItem(harness)
                }
            case .failed(let message):
                // The composer asks the Mac again by itself (`InlineTaskComposer`'s retries).
                Text(message)
            default:
                Text("Loading agents…")
            }
        } label: {
            HStack(spacing: 6) {
                if case .loading = model.agents {
                    CmuxSpinner(role: .inline)
                        .frame(width: 16, height: 16)
                } else if case .failed = model.agents {
                    Image(systemName: "exclamationmark.triangle")
                        .frame(width: 16, height: 16)
                } else {
                    AgentBrandMark(agent: model.family, size: 16, style: .brand)
                }
                Text(model.chipTitle)
                    .lineLimit(1)
            }
            .font(theme.type.chip)
            .foregroundStyle(theme.colors.label2.color)
            .padding(.horizontal, 4)
            .frame(minHeight: InlineTaskComposer.target)
            .contentShape(.rect)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Model, \(model.chipTitle)")
        .accessibilityIdentifier("workspaces.inlineComposer.agent")
    }

    /// One agent in the model menu: a submenu of its models, the agent's name over the model it
    /// runs now; an agent that lists no models is one row.
    @ViewBuilder private func harnessMenuItem(_ harness: AgentHarnessChoice) -> some View {
        let models = harness.models.filter { $0.isCurrent || $0.id == model.shownModelID }
        let isShown = harness.id == model.shownHarnessID
        if models.isEmpty {
            Button {
                actions.pick((harness, nil))
            } label: {
                if isShown { Label(harness.name, systemImage: "checkmark") } else { Text(harness.name) }
                if let reason = harness.unavailableReason { Text(reason) }
            }
            .disabled(!harness.canStart)
        } else {
            Menu {
                ForEach(models) { choice in
                    Button {
                        actions.pick((harness, choice.id))
                    } label: {
                        if isShown, choice.id == model.shownModelID {
                            Label(choice.displayName, systemImage: "checkmark")
                        } else {
                            Text(choice.displayName)
                        }
                        if let reason = choice.unavailableReason { Text(reason) }
                    }
                    .disabled(choice.unavailableReason != nil)
                }
            } label: {
                // Two texts, no icon: iOS draws the second as the row's subtitle (a Label with an
                // icon drops it), the model this agent starts on.
                Text(harness.name)
                if let subtitle = harness.unavailableReason ?? model.startModels[harness.id] { Text(subtitle) }
            }
            .disabled(!harness.canStart)
        }
    }

    /// The effort the task runs at, right of the model (Aziz, 2026-12-15: "just have effort and make
    /// it next to the model, nothing else"): its level in a quieter ink than the model, no capsule
    /// and no arrow, as the model chip; a tap lists the model's levels. A model with no levels
    /// (Haiku) has none, and the row closes up.
    @ViewBuilder private var effortMenu: some View {
        if let effort = model.effort {
            Menu {
                #if DEBUG
                let _ = MenuBuildProbe.built("\(probe).effort")
                #endif
                Picker("Effort", selection: Binding(get: { effort.current }, set: { actions.effort($0) })) {
                    ForEach(effort.levels) { level in
                        // The model's own level says so.
                        Text(level.id == effort.defaultLevel ? "\(level.name) (Default)" : level.name).tag(level.id)
                    }
                }
            } label: {
                Text(effort.title)
                    .lineLimit(1)
                    .font(theme.type.chip)
                    .foregroundStyle(theme.colors.label3)
                    .padding(.horizontal, 4)
                    .frame(minHeight: InlineTaskComposer.target)
                    .contentShape(.rect)
            }
            .menuOrder(.fixed)
            .disabled(model.sending)
            .accessibilityLabel("Effort, \(effort.title)")
            .accessibilityIdentifier("workspaces.inlineComposer.effort")
        }
    }
}

// MARK: Where it runs: the Mac and the folder

/// What the chips above the card show. The Mac's recent folders follow its workspaces' activity,
/// which agents at work reorder several times a second, so the composer reads them through a
/// `MenuSnapshot` that keeps their order while the list holds the same folders.
struct InlineComposerPlaceModel: Equatable {
    struct Mac: Equatable, Hashable {
        var id: String
        var name: String
        /// Why it can't take a task now ("Offline"); nil when it can.
        var unavailable: String?
    }

    /// The team's Macs, the ones that can start a task first; empty only with no Mac on the team.
    var macs: [Mac]
    var mac: Mac?
    var folders: [String]
    var folder: String?
    var browses: Bool

    /// Equal when the menus list the same things, in any order.
    static func same(_ a: Self, _ b: Self) -> Bool {
        a.macs == b.macs && a.mac == b.mac && a.folder == b.folder && a.browses == b.browses
            && a.folders.sameMembers(as: b.folders)
    }
}

/// Why a Mac can't take a task, in the words the device picker draws, which offers another Mac beside them.
struct TaskMacStateText {
    let state: TaskMacUnavailable

    /// In a few words ("Offline · Asleep"). No last-seen time: it would change an open menu as the clock moves.
    var words: String {
        if state == .noAgents {
            return String(localized: "workspaces.inlineComposer.mac.noAgents", defaultValue: "No agents set up", bundle: .module)
        }
        if state == .notConnected {
            return String(localized: "workspaces.inlineComposer.mac.notConnected", defaultValue: "Not connected", bundle: .module)
        }
        let offline = String(localized: "workspaces.inlineComposer.mac.offline", defaultValue: "Offline", bundle: .module)
        return state.offlineReason.map { "\(offline) · \($0.detail)" } ?? offline
    }
}

/// The folder chip and then the device picker, above the card.
struct InlineComposerPlaceMenus: View, Equatable {
    let model: InlineComposerPlaceModel
    /// A start is on its way: neither menu opens. Set on each menu, never around this view, where it
    /// would be outside what `==` skips.
    var sending = false
    var probe = "inline"
    let actions: InlineComposerMenuActions

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.actions === rhs.actions && lhs.model == rhs.model && lhs.sending == rhs.sending && lhs.probe == rhs.probe
    }

    #if DEBUG
    /// Each run's model, by probe (tests: what changed between two runs of the row).
    static var seen: [String: [String]] = [:]
    #endif

    var body: some View {
        #if DEBUG
        let _ = MenuBuildProbe.built("\(probe).place")
        let _ = Self.seen[probe, default: []].append(String(describing: model))
        #endif
        // A plain row, not a horizontal scroll view: chips truncate their names instead.
        HStack(spacing: 8) {
            if let mac = model.mac, mac.unavailable == nil {
                let name = model.folder.map(WorkspaceComposeButton.folderName)
                // The Mac's recent folders, and Browse Folders… for any other one: its Use This
                // Folder button hands the folder back here (`MacFolderPrompts.choose`).
                Menu {
                    #if DEBUG
                    let _ = MenuBuildProbe.built("\(probe).folder")
                    #endif
                    if !model.folders.isEmpty {
                        Picker("Folder", selection: Binding(get: { model.folder ?? "" }, set: { actions.chooseFolder($0) })) {
                            ForEach(model.folders, id: \.self) { path in // visible-only: a menu's rows (the Mac's recent folders), drawn by the system menu
                                Text(WorkspaceComposeButton.folderName(path)).tag(path)
                            }
                        }
                    }
                    if model.browses {
                        Divider()
                        Button("Browse Folders…", systemImage: "folder.badge.plus") { actions.browse() }
                            .accessibilityIdentifier("workspaces.inlineComposer.browseFolders")
                    }
                } label: {
                    InlineComposerChip(title: name ?? "Choose a folder", systemImage: "folder")
                }
                .menuOrder(.fixed)
                .disabled(sending || (model.folders.isEmpty && !model.browses))
                .accessibilityLabel("Folder, \(name ?? "none")")
                .accessibilityIdentifier("workspaces.inlineComposer.folder")
            }
            // After the folder (Aziz, 2026-12-24).
            if !model.macs.isEmpty {
                macMenu
            }
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The device picker: every Mac of the team, the task's own checked. One that can't take a task
    /// is listed with why ("Offline") and can't be picked.
    private var macMenu: some View {
        let name = model.mac?.name ?? String(localized: "workspaces.inlineComposer.mac.none", defaultValue: "Choose a Mac", bundle: .module)
        let away = model.mac?.unavailable
        return Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("\(probe).mac")
            #endif
            ForEach(model.macs, id: \.id) { option in // visible-only: a menu's rows (the team's Macs), drawn by the system menu
                // A toggle, not a picker's option: the row keeps its second line and its checkmark.
                Toggle(isOn: Binding(get: { option.id == model.mac?.id }, set: { _ in actions.chooseMac(option.id) })) {
                    Text(option.name)
                    if let why = option.unavailable { Text(why) }
                }
                .disabled(option.unavailable != nil)
                .accessibilityIdentifier("workspaces.inlineComposer.mac.\(option.id)")
            }
        } label: {
            InlineComposerChip(title: away.map { "\(name) · \($0)" } ?? name,
                               systemImage: away == nil ? "laptopcomputer" : "exclamationmark.triangle")
        }
        .menuOrder(.fixed)
        .disabled(sending)
        .accessibilityLabel(away.map { "Mac, \(name), \($0)" } ?? "Mac, \(name)")
        .accessibilityIdentifier("workspaces.inlineComposer.mac")
    }
}

/// A glass chip above the card: a symbol and its words.
struct InlineComposerChip: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.semibold))
            Text(title).lineLimit(1)
        }
        .font(theme.type.chip)
        .foregroundStyle(theme.colors.label.color)
        .padding(.horizontal, 12)
        .frame(minWidth: InlineTaskComposer.chipHeight + 4, minHeight: InlineTaskComposer.chipHeight)
        .cmuxMobileGlassEffect(.regular.interactive(), in: .capsule)
        .contentShape(.capsule)
    }
}
#endif
