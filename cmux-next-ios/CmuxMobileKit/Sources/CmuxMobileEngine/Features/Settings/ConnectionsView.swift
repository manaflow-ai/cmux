#if os(iOS)
import SwiftUI

struct ConnectionsView: View {
    @Bindable var model: FeatureRootModel

    @State private var pendingEnabledValues: [String: Bool] = [:]
    @State private var showingAddConnection = false
    @State private var showingDevices = false
    @State private var detailEnvironmentID: String?
    @State private var removalTarget: FeatureEnvironment?
    @State private var connectingEnvironmentID: String?
    @State private var connectionErrorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 32) {
                    directConnectionsSection
                    accessSection
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(EngineColors.background)
        .navigationTitle("Environments")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .engineNavigationChrome()
        .sheet(isPresented: $showingAddConnection) {
            ConnectionOnboardingView(
                model: model,
                showsMacEntry: false,
                onConnected: {
                    showingAddConnection = false
                    Task { await model.reloadAfterConnection() }
                },
                onCancel: { showingAddConnection = false }
            )
        }
        .sheet(isPresented: $showingDevices) {
            NavigationStack {
                DevicesView(manager: deviceManager)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { showingDevices = false }.labelStyle(.iconOnly)
                        }
                    }
            }
            .presentationDragIndicator(.visible)
        }
        .sheet(
            isPresented: Binding(
                get: { detailEnvironmentID != nil },
                set: { if !$0 { detailEnvironmentID = nil } }
            )
        ) {
            if let id = detailEnvironmentID {
                NavigationStack {
                    ConnectionDetailView(
                        model: model,
                        environmentID: id,
                        pendingEnabledValues: $pendingEnabledValues,
                        onRemove: {
                            detailEnvironmentID = nil
                            Task { await model.removeEnvironment(id) }
                        }
                    )
                }
                .presentationDragIndicator(.visible)
            }
        }
        .alert(
            "Remove connection?",
            isPresented: Binding(
                get: { removalTarget != nil },
                set: { if !$0 { removalTarget = nil } }
            ),
            presenting: removalTarget
        ) { environment in
            Button("Remove", role: .destructive) {
                Task {
                    await model.removeEnvironment(environment.id)
                    removalTarget = nil
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { environment in
            Text(removalMessage(for: environment))
        }
        .alert(
            "Connection failed",
            isPresented: Binding(
                get: { connectionErrorMessage != nil },
                set: { if !$0 { connectionErrorMessage = nil } }
            )
        ) {
            Button("OK") { connectionErrorMessage = nil }
        } message: {
            Text(connectionErrorMessage ?? "Something went wrong.")
        }
    }

    private var directConnectionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text("Direct")
                    .font(EngineTypography.supportingStrong)
                    .foregroundStyle(EngineColors.textSecondary)
                Spacer(minLength: 0)
                Button("Add") { showingAddConnection = true }
                    .font(EngineTypography.control)
                    .accessibilityIdentifier("connections-add-button")
            }

            if directEnvironments.isEmpty {
                emptyRow("No paired environments")
            } else {
                VStack(spacing: 0) {
                    ForEach(directEnvironments) { environment in
                        directConnectionRow(environment)
                    }
                }
            }
        }
    }

    private func directConnectionRow(_ environment: FeatureEnvironment) -> some View {
        HStack(spacing: 12) {
            Button {
                detailEnvironmentID = environment.id
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: environment.systemImage)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(EngineColors.textSecondary)
                        .frame(width: 25)
                        .accessibilityHidden(true)

                    environmentLabel(
                        name: environment.name,
                        status: ConnectionHubPresentation.status(
                            for: environment,
                            pendingEnabled: pendingEnabledValues[environment.id]
                        ),
                        endpoint: directEndpointLabel(for: environment)
                    )

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows connection details")

            Toggle("Enabled", isOn: enabledBinding(for: environment))
                .labelsHidden()
                .tint(EngineColors.success)
                .disabled(pendingEnabledValues[environment.id] != nil)
                .accessibilityLabel(
                    toggleAccessibilityLabel(
                        name: environment.name,
                        endpoint: directEndpointLabel(for: environment)
                    )
                )
        }
        .frame(minHeight: 70)
        .contextMenu {
            Button(role: .destructive) {
                removalTarget = environment
            } label: {
                Label("Remove connection", systemImage: "trash")
            }
        }
    }

    private func environmentLabel(
        name: String,
        status: ConnectionHubStatus,
        endpoint: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name)
                .font(EngineTypography.homeTitle)
                .foregroundStyle(EngineColors.textPrimary)
                .lineLimit(1)

            HStack(spacing: 7) {
                Circle()
                    .fill(status.color)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                Text(status.title)
                    .fixedSize(horizontal: true, vertical: false)

                if let endpoint {
                    Text(endpoint)
                        .foregroundStyle(EngineColors.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .font(EngineTypography.supporting)
            .foregroundStyle(EngineColors.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func emptyRow(_ message: String) -> some View {
        Text(message)
            .font(EngineTypography.supporting)
            .foregroundStyle(EngineColors.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 38)
    }

    private var accessSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Access")
                .font(EngineTypography.supportingStrong)
                .foregroundStyle(EngineColors.textSecondary)
            Button {
                showingDevices = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(EngineColors.accent)
                        .frame(width: 25)
                        .accessibilityHidden(true)
                    Text("Devices and sessions")
                        .font(EngineTypography.threadBody)
                        .foregroundStyle(EngineColors.textPrimary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(EngineTypography.supportingStrong)
                        .foregroundStyle(EngineColors.textTertiary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func directEndpointLabel(for environment: FeatureEnvironment) -> String? {
        ConnectionHubPresentation.disambiguatingEndpoint(
            environment.endpoint,
            for: environment.name,
            among: directEnvironments.map(\.name)
        )
    }

    private func toggleAccessibilityLabel(name: String, endpoint: String?) -> String {
        guard let endpoint else { return "Enable \(name)" }
        return "Enable \(name), \(endpoint)"
    }

    private func enabledBinding(for environment: FeatureEnvironment) -> Binding<Bool> {
        Binding(
            get: { pendingEnabledValues[environment.id] ?? environment.isEnabled },
            set: { enabled in
                pendingEnabledValues[environment.id] = enabled
                Task {
                    _ = await model.setEnvironmentEnabled(environment.id, enabled: enabled)
                    pendingEnabledValues[environment.id] = nil
                }
            }
        )
    }

    private var directEnvironments: [FeatureEnvironment] {
        ConnectionHubPresentation.directEnvironments(in: model.snapshot.environments)
    }

    private func removalMessage(for environment: FeatureEnvironment) -> String {
        "\(environment.name) will need a new pairing code to be added again."
    }

    private var deviceManager: any FeatureDeviceManaging {
        (model.client as? any FeatureDeviceManaging) ?? EmptyFeatureDeviceManager.shared
    }
}

private struct ConnectionDetailView: View {
    @SwiftUI.Environment(\.dismiss) private var dismiss
    @Bindable var model: FeatureRootModel
    let environmentID: String
    @Binding var pendingEnabledValues: [String: Bool]
    let onRemove: () -> Void

    @State private var showingRemoval = false
    @State private var isUpdatingAutomaticSettlement = false
    @State private var showingPairAgain = false
    @State private var showingEditConnection = false

    var body: some View {
        List {
            if let environment {
                Section {
                    Toggle("Enabled", isOn: enabledBinding(for: environment))
                        .tint(EngineColors.success)
                        .disabled(pendingEnabledValues[environment.id] != nil)
                    LabeledContent(
                        "Status",
                        value: ConnectionHubPresentation.status(
                            for: environment,
                            pendingEnabled: pendingEnabledValues[environment.id]
                        ).title
                    )
                    LabeledContent("Connection", value: environment.source.title)
                    if environment.connectionState == .needsPairing,
                       environment.source == .direct {
                        Text(environment.connectionDetail ?? "The saved pairing was rejected.")
                            .font(EngineTypography.supporting)
                            .foregroundStyle(EngineColors.danger)
                        Button("Pair again") { showingPairAgain = true }
                    }
                }

                if let routes = model.client as? any FeatureEnvironmentRoutesManaging {
                    Section {
                        NavigationLink("Routes") {
                            EnvironmentRoutesView(environmentID: environmentID, manager: routes)
                        }
                    }
                }

                Section("Server") {
                    NavigationLink("Software updates") {
                        EnvironmentUpdatesView(model: model, environmentID: environmentID)
                    }
                    Text(environment.endpoint)
                        .textSelection(.enabled)
                    if environment.source == .direct,
                       model.client is any FeatureSavedConnectionEditing {
                        Button("Edit connection") { showingEditConnection = true }
                    }
                    LabeledContent("Projects", value: "\(projectCount)")
                    if environment.canCustomizeIcon == true || automaticSettlement != nil {
                        NavigationLink("Preferences") {
                            EnvironmentPreferencesView(model: model, environmentID: environmentID)
                        }
                    }
                }

                if let automaticSettlement {
                    Section("Automatic settlement") {
                        Toggle("When a pull request merges", isOn: mergeBinding)
                            .tint(EngineColors.success)
                        Toggle("After inactivity", isOn: inactivityEnabledBinding)
                            .tint(EngineColors.success)
                        if automaticSettlement.afterDays != nil {
                            Stepper(
                                value: inactivityDaysBinding,
                                in: 1...90,
                                step: 1
                            ) {
                                LabeledContent(
                                    "Days",
                                    value: formattedDays(automaticSettlement.afterDays ?? 3)
                                )
                            }
                        }
                    }
                    .disabled(automaticSettlementControlsDisabled)
                }

                Section {
                    Button("Remove connection", role: .destructive) {
                        showingRemoval = true
                    }
                }
            } else {
                ContentUnavailableView("Connection removed", systemImage: "network.slash")
            }
        }
        .scrollContentBackground(.hidden)
        .background(EngineColors.background)
        .navigationTitle(environment?.name ?? "Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
            }
        }
        .confirmationDialog(
            "Remove this connection?",
            isPresented: $showingRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive, action: onRemove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removalMessage)
        }
        .sheet(isPresented: $showingEditConnection) {
            if let environment,
               let editor = model.client as? any FeatureSavedConnectionEditing {
                SavedConnectionEditView(environment: environment, editor: editor) { result in
                    if result == .updatedEndpoint { await model.reloadAfterConnection() }
                }
            }
        }
        .sheet(isPresented: $showingPairAgain) {
            ConnectionOnboardingView(
                model: model,
                showsMacEntry: false,
                initialEndpoint: environment?.endpoint,
                onConnected: {
                    showingPairAgain = false
                    Task { await model.reloadAfterConnection() }
                },
                onCancel: { showingPairAgain = false }
            )
        }
    }

    private var environment: FeatureEnvironment? {
        model.snapshot.environments.first { $0.id == environmentID }
    }

    private var projectCount: Int {
        model.snapshot.projects.count { $0.environmentID == environmentID }
    }

    private var automaticSettlement: FeatureAutomaticSettlementSettings? {
        model.snapshot.preferencesByEnvironment?[environmentID]?.automaticSettlement
    }

    private var automaticSettlementControlsDisabled: Bool {
        isUpdatingAutomaticSettlement
            || pendingEnabledValues[environmentID] != nil
            || environment?.isEnabled != true
            || environment?.connectionState != .connected
    }

    private var mergeBinding: Binding<Bool> {
        Binding(
            get: { automaticSettlement?.onMerge ?? false },
            set: { updateAutomaticSettlement(.onMerge($0)) }
        )
    }

    private var inactivityEnabledBinding: Binding<Bool> {
        Binding(
            get: { automaticSettlement?.afterDays != nil },
            set: { enabled in
                updateAutomaticSettlement(.afterDays(enabled ? 3 : nil))
            }
        )
    }

    private var inactivityDaysBinding: Binding<Double> {
        Binding(
            get: { automaticSettlement?.afterDays ?? 3 },
            set: { updateAutomaticSettlement(.afterDays($0)) }
        )
    }

    private func updateAutomaticSettlement(_ change: FeatureAutomaticSettlementChange) {
        guard !automaticSettlementControlsDisabled else { return }
        isUpdatingAutomaticSettlement = true
        Task {
            _ = await model.updateAutomaticSettlement(
                environmentID: environmentID,
                change: change
            )
            isUpdatingAutomaticSettlement = false
        }
    }

    private func formattedDays(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }

    private var removalMessage: String {
        "A new pairing code will be required to add it again."
    }

    private func enabledBinding(for environment: FeatureEnvironment) -> Binding<Bool> {
        Binding(
            get: { pendingEnabledValues[environment.id] ?? environment.isEnabled },
            set: { enabled in
                pendingEnabledValues[environment.id] = enabled
                Task {
                    _ = await model.setEnvironmentEnabled(environment.id, enabled: enabled)
                    pendingEnabledValues[environment.id] = nil
                }
            }
        )
    }
}

private extension FeatureEnvironment.Source {
    var title: String {
        switch self {
        case .direct: "Direct"
        }
    }

}

private extension ConnectionHubStatus {
    var color: Color {
        switch self {
        case .disabled, .checking: EngineColors.textTertiary
        case .connecting: EngineColors.warning
        case .offline, .needsPairing: EngineColors.danger
        case .online: EngineColors.success
        }
    }
}

private struct SavedConnectionEditView: View {
    @SwiftUI.Environment(\.dismiss) private var dismiss
    let environment: FeatureEnvironment
    let editor: any FeatureSavedConnectionEditing
    let onSaved: @MainActor (FeatureSavedConnectionEditResult) async -> Void
    @State private var label: String
    @State private var endpoint: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(environment: FeatureEnvironment, editor: any FeatureSavedConnectionEditing,
         onSaved: @escaping @MainActor (FeatureSavedConnectionEditResult) async -> Void) {
        self.environment = environment
        self.editor = editor
        self.onSaved = onSaved
        _label = State(initialValue: environment.name)
        _endpoint = State(initialValue: environment.endpoint)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $label)
                TextField("Server address", text: $endpoint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(EngineColors.danger)
                }
            }
            .disabled(saving)
            .scrollContentBackground(.hidden)
            .background(EngineColors.background)
            .navigationTitle("Edit connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly).disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        saving = true
                        errorMessage = nil
                        Task { @MainActor in
                            defer { saving = false }
                            do {
                                let result = try await editor.editSavedConnection(
                                    environmentID: environment.id, label: label, endpoint: endpoint
                                )
                                await onSaved(result)
                                dismiss()
                            } catch { errorMessage = error.localizedDescription }
                        }
                    }
                    .disabled(saving || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }
}

#endif
