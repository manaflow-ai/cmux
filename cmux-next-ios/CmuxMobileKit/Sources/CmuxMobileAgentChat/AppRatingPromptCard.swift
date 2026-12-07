#if os(iOS)
import CmuxMobileDesign
import StoreKit
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Quiet, non-interruptive inline card shown once at the end of a completed agent GUI response
/// when `AppRatingPromptStore` determines the user is eligible to be asked for an App Store rating.
///
/// Geometry & hierarchy (325 pt inner width on 393 pt iPhone; 307 pt on 375 pt iPhone SE):
/// - Container: `cmuxMobileCard` fill + hairline 0.5 pt separator border, 18 pt continuous corner
///   radius, 14 pt horizontal / 13 pt vertical padding — calmer than Permission or Failure cards.
/// - Asking phase: 28×28 star emblem + two-line copy + trailing 44×44 close affordance, over an
///   adaptive action row (`Rate cmux` neutral capsule + `Not now` soft capsule + `Already rated`
///   quiet text button, ~262 pt total) that stacks automatically via `ViewThatFits` at large or
///   accessibility Dynamic Type sizes.
/// - Thanked phase: morphs in place to a single compact confirmation line (`Thanks for rating cmux`)
///   with a green checkmark and dismiss button.
struct AppRatingPromptCard: View {
    let prompt: AppRatingPromptRow
    let onRate: () -> Void
    let onNotNow: () -> Void
    let onAlreadyRated: () -> Void
    let onDismissThanked: () -> Void

    @Environment(\.requestReview) private var requestReview
    @State private var rateTapCount = 0

    /// High-contrast warm gold for the star emblem: ≥3.9:1 on `#F2F2F7` light, ≥12.6:1 on `#1C1C1E` dark.
    private static let starTint = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 1)     // #FFD60A
            : UIColor(red: 0.706, green: 0.412, blue: 0.055, alpha: 1) // #B4690E
    })

    private static let starBadgeFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 0.14)
            : UIColor(red: 0.706, green: 0.412, blue: 0.055, alpha: 0.11)
    })

    var body: some View {
        Group {
            switch prompt.phase {
            case .asking:
                askingContent
                    .transition(.opacity)
            case .thanked:
                thankedContent
                    .transition(.opacity)
            }
        }
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: prompt.phase)
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.cmuxMobileCard, in: .rect(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agentChat.ratingPrompt")
        .sensoryFeedback(.impact(weight: .light), trigger: rateTapCount) { _, _ in
            theme.haptics.isEnabled
        }
    }

    private var askingContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "star.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Self.starTint)
                    .frame(width: 28, height: 28)
                    .background(Self.starBadgeFill, in: .rect(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "mobile.agentChat.rating.title", defaultValue: "Enjoying cmux?", bundle: .module))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(String(localized: "mobile.agentChat.rating.subtitle", defaultValue: "A quick rating on the App Store helps others find us.", bundle: .module))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                Button(action: onNotNow) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .padding(.top, -10)
                .padding(.trailing, -10)
                .accessibilityLabel(String(localized: "mobile.agentChat.rating.dismiss", defaultValue: "Dismiss rating prompt", bundle: .module))
                .accessibilityIdentifier("agentChat.ratingPrompt.dismiss")
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    rateButton(fullWidth: false)
                    notNowButton(fullWidth: false)
                    Spacer(minLength: 4)
                    alreadyRatedButton(fullWidth: false)
                }
                VStack(alignment: .leading, spacing: 6) {
                    rateButton(fullWidth: true)
                    HStack(spacing: 12) {
                        notNowButton(fullWidth: false)
                        alreadyRatedButton(fullWidth: false)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    rateButton(fullWidth: true)
                    notNowButton(fullWidth: true)
                    alreadyRatedButton(fullWidth: true)
                }
            }
        }
    }

    private var thankedContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.cmuxMobileSuccess)
                .accessibilityHidden(true)
            Text(String(localized: "mobile.agentChat.rating.thanks", defaultValue: "Thanks for rating cmux", bundle: .module))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("agentChat.ratingPrompt.thanked")
            Spacer(minLength: 8)
            Button(action: onDismissThanked) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .padding(.vertical, -10)
            .padding(.trailing, -10)
            .accessibilityLabel(String(localized: "mobile.agentChat.rating.dismiss", defaultValue: "Dismiss", bundle: .module))
            .accessibilityIdentifier("agentChat.ratingPrompt.thankedDismiss")
        }
    }

    private func rateButton(fullWidth: Bool) -> some View {
        Button {
            rateTapCount += 1
            onRate()
            AppStoreReviewBridge.request(using: requestReview)
        } label: {
            Text(String(localized: "mobile.agentChat.rating.rate", defaultValue: "Rate cmux", bundle: .module))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(theme.colors.neutralOnAccent)
                .lineLimit(fullWidth ? 2 : 1)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .frame(minHeight: 34)
                .background(theme.colors.neutralAccent, in: Capsule())
                // Expand hit target to HIG 44 pt minimum without inflating visual spacing.
                .padding(.vertical, 5)
                .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .padding(.vertical, -5)
        .accessibilityIdentifier("agentChat.ratingPrompt.rate")
    }

    private func notNowButton(fullWidth: Bool) -> some View {
        Button(action: onNotNow) {
            Text(String(localized: "mobile.agentChat.rating.notNow", defaultValue: "Not now", bundle: .module))
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(fullWidth ? 2 : 1)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .frame(minHeight: 34)
                .background(Color.cmuxMobileFill, in: Capsule())
                .padding(.vertical, 5)
                .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .padding(.vertical, -5)
        .accessibilityIdentifier("agentChat.ratingPrompt.notNow")
    }

    private func alreadyRatedButton(fullWidth: Bool) -> some View {
        Button(action: onAlreadyRated) {
            Text(String(localized: "mobile.agentChat.rating.alreadyRated", defaultValue: "Already rated", bundle: .module))
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(fullWidth ? 2 : 1)
                .multilineTextAlignment(fullWidth ? .center : .leading)
                .padding(.horizontal, 4)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .padding(.vertical, -5)
        .accessibilityIdentifier("agentChat.ratingPrompt.alreadyRated")
    }
}
#endif
