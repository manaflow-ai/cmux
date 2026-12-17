#if os(iOS)
import CmuxMobileDesign
import CmuxMobileSupport
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Cloud → Cloud Machines (the Mac's Machines section, its Cloud machines): the
/// plan's use, each machine's state and cost; a tap pushes its page (Start or Pause, Rename, Idle
/// Pause, Keep, Grow, Snapshots, Archive and Delete, Delete). **+** makes a new machine; archives
/// of deleted machines restore as new ones.
public struct CloudMachinesScreen: View {
    /// The module's catalog, where the plan rows' "2 of 5" resolves (the app bundle has none).
    static var catalogBundle: Bundle { .module }
    @State private var model: CloudMachinesModel
    @State private var creating = false
    /// Opens the Cloud chats through a paired Mac (the shell's Cloud Chats sheet); nil hides it.
    private let openChats: (() -> Void)?

    public init(model: CloudMachinesModel = .live(), openChats: (() -> Void)? = nil) {
        _model = State(initialValue: model)
        self.openChats = openChats
    }

    public var body: some View {
        content
            .navigationTitle(String(localized: "Cloud Machines", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(String(localized: "New Cloud Machine", bundle: .module), systemImage: "plus") { creating = true }
                        .disabled(!model.canAct)
                        .accessibilityIdentifier("cloudMachines.new")
                }
            }
            .cmuxRefreshable { await model.load() }
            .task { await model.load() }
            .sheet(isPresented: $creating) { NewCloudMachineSheet(model: model) }
            .modifier(CloudMachineAlerts(model: model, showsFailure: !model.showsDetail))
            .background(theme.colors.bgGrouped.color.ignoresSafeArea())
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            CmuxSpinner(label: Text("Loading Cloud machines…", bundle: .module))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("cloudMachines.loading")
        case .failed(let message):
            ContentUnavailableView {
                Label(String(localized: "Couldn't load Cloud machines", bundle: .module), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(String(localized: "Try Again", bundle: .module)) { Task { await model.load() } }.buttonStyle(.borderedProminent)
            }
            .accessibilityIdentifier("cloudMachines.failed")
        case .loaded:
            list
        }
    }

    private var list: some View {
        List {
            if let plan = model.plan {
                Section {
                    LabeledContent(String(localized: "Plan", bundle: .module), value: plan.planID.capitalized)
                    LabeledContent(String(localized: "Running", bundle: .module), value: String(localized: "mobile.cloud.countOf", defaultValue: "\(plan.active) of \(plan.maxActive)", bundle: .module))
                    LabeledContent(String(localized: "Saved", bundle: .module), value: String(localized: "mobile.cloud.countOf", defaultValue: "\(plan.saved) of \(plan.maxSaved)", bundle: .module))
                    if let used = plan.hoursUsed {
                        LabeledContent(String(localized: "Machine hours", bundle: .module), value: plan.hoursIncluded.map { String(localized: "mobile.cloud.hoursOf", defaultValue: "\(used.formatted(.number.precision(.fractionLength(0...1)))) of \($0.formatted())", bundle: .module) }
                            ?? used.formatted(.number.precision(.fractionLength(0...1))))
                    }
                }
                .accessibilityIdentifier("cloudMachines.plan")
            }
            if !model.machines.isEmpty {
                Section(String(localized: "Machines", bundle: .module)) {
                    ForEach(model.sorted) { machine in
                        NavigationLink {
                            CloudMachineDetail(model: model, id: machine.id, openChats: openChats)
                        } label: {
                            CloudMachineRow(machine: machine, busy: model.busyID == machine.id)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if machine.status == .running {
                                Button(String(localized: "Pause", bundle: .module), systemImage: "pause") { Task { await model.pause(machine) } }.tint(.orange).disabled(!model.canAct)
                            } else if machine.status == .paused {
                                Button(String(localized: "Start", bundle: .module), systemImage: "play") { Task { await model.start(machine) } }.tint(.green).disabled(!model.canAct)
                            }
                        }
                        .accessibilityIdentifier("cloudMachines.row.\(machine.id)")
                    }
                }
            }
            if !model.archives.isEmpty {
                Section {
                    ForEach(model.archives) { archive in
                        CloudSnapshotRow(model: model, snapshot: archive)
                    }
                } header: {
                    Text("Archives", bundle: .module)
                } footer: {
                    Text("A deleted machine's disk, kept for a while. Restore makes a new machine from it.", bundle: .module)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .overlay {
            if model.machines.isEmpty && model.archives.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No Cloud Machines", bundle: .module), systemImage: "cloud")
                } description: {
                    Text("A Cloud machine runs your agents while your Mac sleeps.", bundle: .module)
                } actions: {
                    Button(String(localized: "New Cloud Machine", bundle: .module)) { creating = true }.buttonStyle(.borderedProminent).disabled(!model.canAct)
                }
                .accessibilityIdentifier("cloudMachines.empty")
            }
        }
        .accessibilityIdentifier("cloudMachines.list")
    }
}

/// One machine: its name, state, size and cost.
struct CloudMachineRow: View {
    let machine: CloudMachine
    let busy: Bool

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(cloudMachineColor(machine.status)).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(machine.title).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                Text(subtitle).font(theme.type.meta).foregroundStyle(theme.colors.label2)
            }
            Spacer(minLength: 8)
            if busy || machine.status.isTransition { CmuxSpinner() }
        }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        [cloudMachineStatusTitle(machine.status), machine.size.summary, machine.cost(now: .now)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

func cloudMachineColor(_ status: CloudMachine.Status) -> Color {
    switch status {
    case .running: .green
    case .starting, .provisioning: .blue
    case .pausing, .paused: .orange
    case .failed: .red
    case .deleting: Color(uiColor: .tertiaryLabel)
    }
}

func cloudMachineStatusTitle(_ status: CloudMachine.Status) -> String {
    switch status {
    case .provisioning: String(localized: "Setting up", bundle: .module)
    case .starting: String(localized: "Starting", bundle: .module)
    case .running: String(localized: "Running", bundle: .module)
    case .pausing: String(localized: "Pausing", bundle: .module)
    case .paused: String(localized: "Paused", bundle: .module)
    case .deleting: String(localized: "Deleting", bundle: .module)
    case .failed: String(localized: "Failed", bundle: .module)
    }
}

func idlePauseTitle(_ minutes: Int) -> String {
    switch minutes {
    case 0: String(localized: "Off", bundle: .module)
    case 60: String(localized: "1 hour", bundle: .module)
    case 120: String(localized: "2 hours", bundle: .module)
    default: String(localized: "\(minutes) minutes", bundle: .module)
    }
}

/// A snapshot or archive: its name, size and date; Restore as a new machine, or Delete.
struct CloudSnapshotRow: View {
    let model: CloudMachinesModel
    let snapshot: CloudMachineSnapshot
    @State private var deleting = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(snapshot.title).font(theme.type.rowTitle)
                Text(detail).font(theme.type.meta).foregroundStyle(theme.colors.label2)
            }
            Spacer(minLength: 8)
            if model.busyID == snapshot.id || snapshot.status == "creating" { CmuxSpinner() }
        }
        .accessibilityElement(children: .combine)
        .contextMenu { buttons }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { buttons }
        .confirmationDialog(String(localized: "mobile.chief.machines.delete", defaultValue: "Delete \(snapshot.title)?", bundle: .module), isPresented: $deleting, titleVisibility: .visible) {
            Button(String(localized: "Delete Snapshot", bundle: .module), role: .destructive) { Task { await model.deleteSnapshot(snapshot) } }
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
        } message: {
            Text("It can't be restored after this.", bundle: .module)
        }
        .accessibilityIdentifier("cloudMachines.snapshot.\(snapshot.id)")
    }

    @ViewBuilder private var buttons: some View {
        Button(String(localized: "Restore as New Machine", bundle: .module), systemImage: "arrow.counterclockwise") { Task { await model.restore(snapshot) } }
            .disabled(!model.canAct || !snapshot.ready)
        Button(String(localized: "Delete", bundle: .module), systemImage: "trash", role: .destructive) { deleting = true }
            .disabled(!model.canAct)
    }

    private var detail: String {
        var parts = [CloudMachine.Size.gigabytes(snapshot.sizeMB)]
        if let at = snapshot.createdAt { parts.append(at.formatted(date: .abbreviated, time: .shortened)) }
        if let until = snapshot.archiveUntil { parts.append(String(localized: "kept until \(until.formatted(date: .abbreviated, time: .omitted))", bundle: .module)) }
        if !snapshot.ready { parts.append(snapshot.status.capitalized) }
        return parts.joined(separator: " · ")
    }
}

/// The page's refusal alert and approval note.
struct CloudMachineAlerts: ViewModifier {
    let model: CloudMachinesModel
    var showsFailure = true

    func body(content: Content) -> some View {
        content
            .alert(String(localized: "Couldn't do that", bundle: .module), isPresented: Binding(get: { showsFailure && model.shownFailure != nil }, set: { if !$0 { model.dismissFailure() } })) {
                Button(String(localized: "OK", bundle: .module), role: .cancel) {}
            } message: {
                Text(model.shownFailure ?? "")
            }
            .alert(String(localized: "Waiting for approval", bundle: .module), isPresented: Binding(get: { showsFailure && model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
                Button(String(localized: "OK", bundle: .module), role: .cancel) {}
            } message: {
                Text(model.notice ?? "")
            }
    }
}

/// New Cloud Machine: a name and a memory size the plan allows (the Mac's New Cloud Machine sheet).
struct NewCloudMachineSheet: View {
    let model: CloudMachinesModel
    @State private var name = ""
    @State private var memoryMB: Int?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "Name (optional)", bundle: .module), text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("cloudMachines.new.name")
                }
                Section {
                    Picker(String(localized: "Memory", bundle: .module), selection: Binding(get: { memoryMB ?? choices.first ?? 4096 }, set: { memoryMB = $0 })) {
                        ForEach(choices, id: \.self) { mb in Text(CloudMachine.Size.gigabytes(mb)).tag(mb) }
                    }
                } footer: {
                    Text("2 vCPU and a 16 GB disk. You pay while it runs; it pauses when idle.", bundle: .module)
                }
            }
            .navigationTitle(String(localized: "New Cloud Machine", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "Cancel", bundle: .module)) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Create", bundle: .module)) {
                        let size = memoryMB ?? choices.first
                        dismiss()
                        Task { await model.create(name: name, memoryMB: size) }
                    }
                    .disabled(!model.canAct)
                    .accessibilityIdentifier("cloudMachines.new.create")
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var choices: [Int] { model.plan?.memoryChoicesMB ?? [CloudMachine.Size.newMachine.memoryMB ?? 4096] }
}

/// One machine's page: its state and cost, then every action the Mac has for it.
struct CloudMachineDetail: View {
    let model: CloudMachinesModel
    let id: String
    var openChats: (() -> Void)?
    @State private var renaming = false
    @State private var newName = ""
    @State private var snapshotting = false
    @State private var snapshotName = ""
    @State private var deleting = false
    @State private var archiving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let machine = model.machine(id) {
                List {
                    Section {
                        LabeledContent(String(localized: "Status", bundle: .module), value: cloudMachineStatusTitle(machine.status))
                        LabeledContent(String(localized: "Size", bundle: .module), value: machine.size.summary)
                        if let cost = machine.cost(now: .now) { LabeledContent(String(localized: "Cost", bundle: .module), value: cost) }
                        if let active = machine.lastActiveAt {
                            LabeledContent(String(localized: "Last active", bundle: .module), value: active.formatted(.relative(presentation: .named)))
                        }
                        if let evict = machine.evictAt, !machine.keep {
                            LabeledContent(String(localized: "Deleted automatically", bundle: .module), value: evict.formatted(date: .abbreviated, time: .omitted))
                        }
                    } footer: {
                        if let note = machine.note { Text(note) }
                    }
                    Section {
                        powerButton(machine)
                        Button(String(localized: "Rename…", bundle: .module), systemImage: "pencil") {
                            newName = machine.name ?? ""
                            renaming = true
                        }
                        .accessibilityIdentifier("cloudMachines.rename")
                    }
                    .disabled(!model.canAct)
                    if let openChats, machine.status == .running {
                        Section {
                            Button(String(localized: "Agent Chats", bundle: .module), systemImage: "bubble.left.and.bubble.right") { openChats() }
                                .accessibilityIdentifier("cloudMachines.chats")
                        } footer: {
                            Text("Open and start agent chats on it through your Mac.", bundle: .module)
                        }
                    }
                    Section {
                        Picker(selection: Binding(get: { machine.idlePauseMinutes }, set: { minutes in Task { await model.setIdlePause(machine, minutes: minutes) } })) {
                            ForEach(Self.idleChoices(machine), id: \.self) { Text(idlePauseTitle($0)).tag($0) }
                        } label: {
                            Label(String(localized: "Pause When Idle", bundle: .module), systemImage: "moon.zzz")
                        }
                        .accessibilityIdentifier("cloudMachines.idle")
                        Toggle(isOn: Binding(get: { machine.keep }, set: { keep in Task { await model.setKeep(machine, keep) } })) {
                            Label(String(localized: "Keep", bundle: .module), systemImage: "pin")
                        }
                        .accessibilityIdentifier("cloudMachines.keep")
                        if !growChoices(machine).isEmpty {
                            Menu {
                                ForEach(growChoices(machine), id: \.self) { mb in
                                    Button(CloudMachine.Size.gigabytes(mb)) { Task { await model.grow(machine, memoryMB: mb) } }
                                }
                            } label: {
                                Label(String(localized: "Grow Memory", bundle: .module), systemImage: "arrow.up.right.square")
                            }
                            .accessibilityIdentifier("cloudMachines.grow")
                        }
                    } footer: {
                        Text("Keep stops cmux from deleting it automatically. A machine can grow but not shrink.", bundle: .module)
                    }
                    .disabled(!model.canAct || machine.status.isTransition)
                    Section {
                        ForEach(model.snapshots(of: machine.id)) { CloudSnapshotRow(model: model, snapshot: $0) }
                        Button(String(localized: "Take Snapshot…", bundle: .module), systemImage: "camera") {
                            snapshotName = ""
                            snapshotting = true
                        }
                        .disabled(!model.canAct || !(machine.status == .running || machine.status == .paused))
                        .accessibilityIdentifier("cloudMachines.snapshot")
                    } header: {
                        Text("Snapshots", bundle: .module)
                    }
                    Section {
                        if machine.status == .paused || machine.status == .failed {
                            Button(String(localized: "Archive and Delete…", bundle: .module), systemImage: "archivebox", role: .destructive) { archiving = true }
                                .accessibilityIdentifier("cloudMachines.archive")
                        }
                        Button(String(localized: "Delete Machine…", bundle: .module), systemImage: "trash", role: .destructive) { deleting = true }
                            .accessibilityIdentifier("cloudMachines.delete")
                    }
                    .disabled(!model.canAct || machine.status == .deleting)
                }
                .listStyle(.insetGrouped)
                .navigationTitle(machine.title)
                .alert(String(localized: "Rename Machine", bundle: .module), isPresented: $renaming) {
                    TextField(String(localized: "Name", bundle: .module), text: $newName)
                    Button(String(localized: "mobile.chief.cloudMachines.renameConfirm", defaultValue: "Rename", bundle: .module)) { Task { await model.rename(machine, to: newName) } }
                    Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
                }
                .alert(String(localized: "mobile.chief.machines.snapshotTitle", defaultValue: "Take Snapshot", bundle: .module), isPresented: $snapshotting) {
                    TextField(String(localized: "Name (optional)", bundle: .module), text: $snapshotName)
                    Button(String(localized: "mobile.chief.cloudMachines.snapshotConfirm", defaultValue: "Take Snapshot", bundle: .module)) { Task { await model.takeSnapshot(machine, name: snapshotName) } }
                    Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
                } message: {
                    Text("Saves the machine's disk so you can restore it as a new machine.", bundle: .module)
                }
                .confirmationDialog(String(localized: "mobile.chief.machines.delete", defaultValue: "Delete \(machine.title)?", bundle: .module), isPresented: $deleting, titleVisibility: .visible) {
                    Button(String(localized: "mobile.chief.cloudMachines.deleteConfirm", defaultValue: "Delete Machine", bundle: .module), role: .destructive) {
                        dismiss()
                        Task { await model.delete(machine) }
                    }
                    .accessibilityIdentifier("cloudMachines.delete.confirm")
                    Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
                } message: {
                    Text("Its disk and everything on it are gone for good.", bundle: .module)
                }
                .confirmationDialog(String(localized: "mobile.chief.machines.archiveAndDelete", defaultValue: "Archive and delete \(machine.title)?", bundle: .module), isPresented: $archiving, titleVisibility: .visible) {
                    Button(String(localized: "mobile.chief.cloudMachines.archiveConfirm", defaultValue: "Archive and Delete", bundle: .module), role: .destructive) {
                        dismiss()
                        Task { await model.archiveAndDelete(machine) }
                    }
                    Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
                } message: {
                    Text("cmux keeps its disk as an archive you can restore for a while, then deletes the machine.", bundle: .module)
                }
            } else {
                ContentUnavailableView(String(localized: "Machine deleted", bundle: .module), systemImage: "trash")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .modifier(CloudMachineAlerts(model: model, showsFailure: model.showsDetail))
        .onAppear { model.showsDetail = true }
        .onDisappear { model.showsDetail = false }
        .accessibilityIdentifier("cloudMachines.detail")
    }

    @ViewBuilder private func powerButton(_ machine: CloudMachine) -> some View {
        switch machine.status {
        case .running:
            Button(String(localized: "Pause", bundle: .module), systemImage: "pause.circle") { Task { await model.pause(machine) } }
                .accessibilityIdentifier("cloudMachines.pause")
        case .paused:
            Button(String(localized: "Start", bundle: .module), systemImage: "play.circle") { Task { await model.start(machine) } }
                .accessibilityIdentifier("cloudMachines.start")
        default:
            Label(cloudMachineStatusTitle(machine.status), systemImage: "hourglass").foregroundStyle(theme.colors.label2)
        }
    }

    static func idleChoices(_ machine: CloudMachine) -> [Int] {
        Array(Set(CloudMachine.idlePauseChoices + [machine.idlePauseMinutes])).sorted()
    }

    private func growChoices(_ machine: CloudMachine) -> [Int] {
        let current = machine.size.memoryMB ?? 0
        return (model.plan?.memoryChoicesMB ?? []).filter { $0 > current }
    }
}
#endif
