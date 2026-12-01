#if os(iOS)
import SwiftUI

struct SettingsDiagnosticsView: View {
    private let diagnostics = NativeDiagnostics.shared
    @State private var confirmingClear = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Crash and slow-launch reports from iOS. Reports can arrive on a later launch. An empty list does not mean the app never crashed.")
                    .font(EngineTypography.supporting)
                    .foregroundStyle(EngineColors.textSecondary)

                if let error = diagnostics.storageError {
                    Text(error).foregroundStyle(EngineColors.danger)
                }
                if diagnostics.reports.isEmpty {
                    Text("No reports received.")
                        .foregroundStyle(EngineColors.textSecondary)
                }
                ForEach(diagnostics.reports) { report in
                    NavigationLink {
                        DiagnosticReportView(report: report)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(report.title)
                                .font(EngineTypography.threadBody)
                            Text(report.periodEnd.formatted(date: .abbreviated, time: .shortened))
                                .font(EngineTypography.supporting)
                                .foregroundStyle(EngineColors.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().overlay(EngineColors.separator)
                }
                if !diagnostics.reports.isEmpty || diagnostics.storageError != nil {
                    Button("Clear saved reports", role: .destructive) {
                        confirmingClear = true
                    }
                }
            }
            .padding(20)
        }
        .foregroundStyle(EngineColors.textPrimary)
        .background(EngineColors.background)
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .engineNavigationChrome()
        .confirmationDialog("Clear saved reports?", isPresented: $confirmingClear) {
            Button("Clear reports", role: .destructive) { diagnostics.clear() }
        } message: {
            Text("This removes up to five saved reports from this device.")
        }
    }
}

private struct DiagnosticReportView: View {
    let report: NativeDiagnosticReport
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Reporting period: \(report.periodStart.formatted()) to \(report.periodEnd.formatted())")
                    .font(EngineTypography.supporting)
                    .foregroundStyle(EngineColors.textSecondary)
                if let json = report.json {
                    Text("Review before sharing. Reports can include app exception details.")
                        .font(EngineTypography.supporting)
                        .foregroundStyle(EngineColors.textSecondary)
                    HStack(spacing: 24) {
                        Button {
                            UIPasteboard.general.string = json
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : "Copy report", systemImage: "doc.on.doc")
                        }
                        ShareLink(item: json) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    }
                    Text(verbatim: json)
                        .font(EngineTypography.code)
                        .textSelection(.enabled)
                } else {
                    Text("This report exceeded the 256 KB limit. Only its reporting period was saved.")
                        .font(EngineTypography.supporting)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(EngineColors.textPrimary)
        .background(EngineColors.background)
        .navigationTitle(report.title)
        .navigationBarTitleDisplayMode(.inline)
        .engineNavigationChrome()
    }
}

#endif
