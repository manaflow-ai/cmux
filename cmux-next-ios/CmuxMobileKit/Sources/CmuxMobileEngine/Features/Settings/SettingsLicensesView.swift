#if os(iOS)
import SwiftUI

struct SettingsLicensesView: View {
    @State private var licenses: [NativeLicense] = []
    @State private var search = ""
    @State private var loadFailed = false

    private var filteredLicenses: [NativeLicense] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? licenses : licenses.filter {
            $0.name.localizedStandardContains(query)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if loadFailed {
                    Text("Could not load bundled license notices.")
                        .foregroundStyle(EngineColors.danger)
                        .padding(20)
                } else if !search.isEmpty, filteredLicenses.isEmpty {
                    Text("No matching dependencies.")
                        .foregroundStyle(EngineColors.textSecondary)
                        .padding(20)
                }
                ForEach(filteredLicenses) { license in
                    NavigationLink {
                        LicenseNoticeView(license: license)
                    } label: {
                        HStack(spacing: 12) {
                            Text(license.name)
                                .font(EngineTypography.threadBody)
                            Spacer(minLength: 8)
                            Text(license.versionLabel)
                                .font(EngineTypography.supporting)
                                .foregroundStyle(EngineColors.textSecondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(EngineColors.textTertiary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().overlay(EngineColors.separator).padding(.horizontal, 20)
                }
            }
            .padding(.vertical, 8)
        }
        .foregroundStyle(EngineColors.textPrimary)
        .background(EngineColors.background)
        .searchable(text: $search, prompt: "Find a dependency")
        .navigationTitle("Open source licenses")
        .navigationBarTitleDisplayMode(.inline)
        .engineNavigationChrome()
        .task {
            do {
                licenses = try NativeLicenseCatalog.load()
            } catch {
                loadFailed = true
            }
        }
    }
}

private struct LicenseNoticeView: View {
    let license: NativeLicense

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(license.version)
                    .font(EngineTypography.supporting)
                    .foregroundStyle(EngineColors.textSecondary)
                ForEach(license.notices, id: \.sourceURL) { notice in
                    Link("Source", destination: notice.sourceURL)
                    Text(verbatim: notice.text)
                        .font(EngineTypography.supporting)
                        .textSelection(.enabled)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(EngineColors.textPrimary)
        .background(EngineColors.background)
        .navigationTitle(license.name)
        .navigationBarTitleDisplayMode(.inline)
        .engineNavigationChrome()
    }
}

#endif
