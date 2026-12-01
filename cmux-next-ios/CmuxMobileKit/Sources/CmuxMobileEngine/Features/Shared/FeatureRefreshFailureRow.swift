#if os(iOS)
import SwiftUI

struct FeatureRefreshFailureRow: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(EngineColors.warning)
            Text(message)
                .font(EngineTypography.supporting)
                .foregroundStyle(EngineColors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry", action: retry)
                .font(EngineTypography.control.weight(.semibold))
        }
        .accessibilityElement(children: .contain)
    }
}

#endif
