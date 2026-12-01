import SwiftUI

struct EnvironmentUpdatesView: View {
    @Bindable var model: FeatureRootModel
    let environmentID: String
    @State private var descriptor: EnvironmentDescriptor?
    @State private var busy = false
    @State private var notice: String?

    var body: some View {
        Form {
            Section("cmux Server") {
                if let descriptor {
                    LabeledContent("Installed", value: descriptor.serverVersion)
                }
                if busy {
                    Label("Checking host…", systemImage: "arrow.clockwise")
                }
                Button("Refresh status") { Task { await check() } }
                if let descriptor,
                   (descriptor.orchestrationProtocolVersion ?? 1) <= OrchestrationProtocolVersion.v2.rawValue {
                    Text("Update cmux on this Mac to install server updates.")
                        .font(.footnote)
                        .foregroundStyle(T3Colors.textSecondary)
                }
                if let notice { Text(notice).font(.footnote) }
            }
            Section {
                NavigationLink("Provider updates") {
                    ProvidersSettingsView(model: model, environmentID: environmentID)
                }
                .disabled(descriptor?.orchestrationProtocolVersion != OrchestrationProtocolVersion.v2.rawValue)
            }
        }
        .disabled(busy)
        .scrollContentBackground(.hidden)
        .background(T3Colors.background)
        .navigationTitle("Software updates")
        .navigationBarTitleDisplayMode(.inline)
        .task { await check() }
    }

    private func check() async {
        guard !busy else { return }
        busy = true
        notice = nil
        defer { busy = false }
        do {
            let current = try await model.client.environmentDescriptor(environmentID: environmentID)
            descriptor = current
            if let version = current.orchestrationProtocolVersion,
               version > OrchestrationProtocolVersion.v2.rawValue {
                throw OrchestrationProtocolError.unsupportedServerVersion(version)
            }
            if OutdatedHostUpdate.requiresHostUpdate(current) {
                notice = "Update cmux on this host to connect."
            } else {
                notice = "Compatible with this app."
            }
        } catch is CancellationError {} catch { notice = error.localizedDescription }
    }
}
