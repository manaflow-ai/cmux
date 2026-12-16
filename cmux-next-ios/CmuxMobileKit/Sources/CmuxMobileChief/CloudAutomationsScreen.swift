#if os(iOS)
import CmuxMobileDesign
import CmuxMobileSupport
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Automations (the Mac's Automations page, its Cloud automations): Needs you, Today,
/// Later and Paused, each row's schedule and next run; a tap pushes its detail (Run now, Pause or
/// Resume, Delete, History). Swipe a row to pause or delete it.
public struct CloudAutomationsScreen: View {
    @State private var model: CloudAutomationsModel
    @State private var deleting: CloudAutomation?

    public init(model: CloudAutomationsModel = .live()) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        content
            .navigationTitle(String(localized: "Automations", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .cmuxRefreshable { await model.load() }
            .task { await model.load() }
            .modifier(CloudAutomationAlerts(model: model, deleting: $deleting, showsFailure: !model.showsDetail))
            .background(theme.colors.bgGrouped.color.ignoresSafeArea())
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            CmuxSpinner(label: Text("Loading automations…", bundle: .module))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("automations.loading")
        case .failed(let message):
            ContentUnavailableView {
                Label(String(localized: "Couldn't load automations", bundle: .module), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(String(localized: "Try Again", bundle: .module)) { Task { await model.load() } }.buttonStyle(.borderedProminent)
            }
            .accessibilityIdentifier("automations.failed")
        case .loaded:
            list
        }
    }

    private var list: some View {
        let sections = model.sections(now: .now)
        return List {
            ForEach(sections, id: \.0) { section, rows in
                Section(section.title) {
                    ForEach(rows) { row in
                        // A view link: Settings' stack path holds only its own routes.
                        NavigationLink {
                            CloudAutomationDetail(model: model, id: row.id)
                        } label: {
                            CloudAutomationRow(row: row, busy: model.busyID == row.id)
                        }
                        .contextMenu { CloudAutomationActions(model: model, row: row, deleting: $deleting) }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(String(localized: "Delete", bundle: .module), systemImage: "trash", role: .destructive) { deleting = row }
                                .disabled(!model.canAct)
                            Button(row.enabled ? String(localized: "Pause", bundle: .module) : String(localized: "Resume", bundle: .module), systemImage: row.enabled ? "pause" : "play") {
                                Task { await model.setEnabled(row, !row.enabled) }
                            }
                            .tint(.orange)
                            .disabled(!model.canAct)
                        }
                        .accessibilityIdentifier("automations.row.\(row.id)")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .overlay {
            if sections.isEmpty {
                ContentUnavailableView(String(localized: "No Automations", bundle: .module), systemImage: "clock.badge.checkmark",
                                       description: Text("Ask your Chief (\"every weekday at 9, summarize my PRs\") to make one.", bundle: .module))
                    .accessibilityIdentifier("automations.empty")
            }
        }
        .accessibilityIdentifier("automations.list")
    }
}

/// One automation: its name, schedule and next run, and how its last run ended.
struct CloudAutomationRow: View {
    let row: CloudAutomation
    let busy: Bool

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(automationColor(row.last)).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                if !subtitle.isEmpty {
                    Text(subtitle).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                }
            }
            Spacer(minLength: 8)
            if busy { CmuxSpinner() }
        }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts = [row.schedule]
        if !row.enabled { parts.append(String(localized: "Paused", bundle: .module)) }
        if row.needsYou { parts.append(String(localized: "Last run failed", bundle: .module)) }
        if row.enabled, let next = row.nextRun {
            parts.append(String(localized: "next \(next.formatted(.relative(presentation: .named)))", bundle: .module))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

func automationColor(_ result: CloudAutomation.LastResult) -> Color {
    switch result {
    case .succeeded: .green
    case .failed: .red
    case .running: .blue
    case .skipped: .orange
    case .none: Color(uiColor: .tertiaryLabel)
    }
}

/// Run now, Pause or Resume and Delete: the row's menu and the detail's buttons.
struct CloudAutomationActions: View {
    let model: CloudAutomationsModel
    let row: CloudAutomation
    @Binding var deleting: CloudAutomation?

    var body: some View {
        Group {
            buttons
        }
        .disabled(!model.canAct)
    }

    @ViewBuilder private var buttons: some View {
        Button(String(localized: "Run Now", bundle: .module), systemImage: "play.circle") { Task { await model.runNow(row) } }
            .accessibilityIdentifier("automations.run")
        Button(row.enabled ? String(localized: "Pause", bundle: .module) : String(localized: "Resume", bundle: .module), systemImage: row.enabled ? "pause.circle" : "play") {
            Task { await model.setEnabled(row, !row.enabled) }
        }
        .accessibilityIdentifier("automations.toggle")
        Button(String(localized: "Delete", bundle: .module), systemImage: "trash", role: .destructive) { deleting = row }
            .accessibilityIdentifier("automations.delete")
    }
}

/// The page's questions and notes: Delete's confirmation, a refusal, a run that started.
struct CloudAutomationAlerts: ViewModifier {
    let model: CloudAutomationsModel
    @Binding var deleting: CloudAutomation?
    /// Whether this view shows a refusal (one presenter at a time: the list, or the pushed page).
    var showsFailure = true
    var deleted: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(deleting.map { "Delete \($0.name)?" } ?? "",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { row in
                Button(String(localized: "Delete Automation", bundle: .module), role: .destructive) {
                    deleted?()
                    Task { await model.delete(row) }
                }
                .accessibilityIdentifier("automations.delete.confirm")
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
            } message: { _ in
                Text("It stops running. Its run history stays.", bundle: .module)
            }
            .alert(String(localized: "Couldn't do that", bundle: .module), isPresented: Binding(get: { showsFailure && model.shownFailure != nil }, set: { if !$0 { model.dismissFailure() } })) {
                Button(String(localized: "OK", bundle: .module), role: .cancel) {}
            } message: {
                Text(model.shownFailure ?? "")
            }
    }
}

/// One automation's page: what it does, its schedule, Run now, Pause or Resume, Delete, and its
/// last runs (the Mac's detail pane and History).
struct CloudAutomationDetail: View {
    let model: CloudAutomationsModel
    let id: String
    @State private var deleting: CloudAutomation?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let row = model.automation(id) {
                List {
                    Section {
                        LabeledContent(String(localized: "Schedule", bundle: .module), value: row.schedule)
                        LabeledContent(String(localized: "Status", bundle: .module), value: row.enabled ? String(localized: "On", bundle: .module) : String(localized: "Paused", bundle: .module))
                        if row.enabled, let next = row.nextRun {
                            LabeledContent(String(localized: "Next run", bundle: .module), value: next.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    if !row.task.isEmpty {
                        Section(String(localized: "Does", bundle: .module)) { Text(row.task).font(theme.type.body).textSelection(.enabled) }
                    }
                    Section {
                        CloudAutomationActions(model: model, row: row, deleting: $deleting)
                    } footer: {
                        if model.startedID == row.id {
                            Text("\(row.name) is running.", bundle: .module).accessibilityIdentifier("automations.started")
                        }
                    }
                    Section(String(localized: "History", bundle: .module)) {
                        if row.runs.isEmpty {
                            Text("No runs yet.", bundle: .module).foregroundStyle(theme.colors.label2)
                        }
                        ForEach(row.runs.prefix(20)) { run in
                            HStack(spacing: 10) {
                                Circle().fill(automationColor(run.result)).frame(width: 7, height: 7).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(run.at.formatted(date: .abbreviated, time: .shortened)).font(theme.type.rowTitle)
                                    Text([run.result.rawValue, run.trigger, run.reason].compactMap(\.self).joined(separator: " · "))
                                        .font(theme.type.meta).foregroundStyle(theme.colors.label2)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .navigationTitle(row.name)
            } else {
                ContentUnavailableView(String(localized: "Automation deleted", bundle: .module), systemImage: "trash")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .modifier(CloudAutomationAlerts(model: model, deleting: $deleting, showsFailure: model.showsDetail, deleted: { dismiss() }))
        .onAppear { model.showsDetail = true }
        .onDisappear { model.showsDetail = false }
        .accessibilityIdentifier("automations.detail")
    }
}
#endif
