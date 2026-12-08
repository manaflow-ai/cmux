#if os(iOS)
import CmuxMobileDesign
import StoreKit
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Quiet, non-interruptive inline card shown once at the end of a completed agent GUI response
/// when `AppRatingPromptStore` determines the user is eligible to be asked for an App Store rating.
///
/// Transition choreography after tapping "Rate cmux":
/// 1. Light haptic fires on frame 0 and `AppStoreReviewBridge.request(using:)` invokes StoreKit's
///    native 5-star review dialog immediately.
/// 2. The leading 28×28 star emblem smoothly morphs in place (`symbolEffect(.replace)`) into a
///    soft green checkmark badge while the headline crossfades from "Enjoying cmux?" to
///    "Thanks for rating cmux" at the exact same anchor.
/// 3. The subtitle and action row fade/scale out smoothly while the transcript list springs the
///    card height from asking (~124 pt) down to the compact confirmation (~56 pt) with
///    `.cmuxMobileSmooth` (0.35 s critically damped; crossfade under Reduce Motion).
/// 4. Once the user dismisses Apple's 5-star sheet and returns to the chat (`scenePhase == .active`),
///    the confirmation lingers calmly for 2.4 s and then smoothly collapses away on its own.
struct AppRatingPromptCard: View {
    let prompt: AppRatingPromptRow
    let autoDismissThanked: Bool
    let onRate: () -> Void
    let onNotNow: () -> Void
    let onAlreadyRated: () -> Void
    let onDismissThanked: () -> Void

    @Environment(\.requestReview) private var requestReview
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rateTapCount = 0

    init(
        prompt: AppRatingPromptRow,
        autoDismissThanked: Bool = true,
        onRate: @escaping () -> Void,
        onNotNow: @escaping () -> Void,
        onAlreadyRated: @escaping () -> Void,
        onDismissThanked: @escaping () -> Void
    ) {
        self.prompt = prompt
        self.autoDismissThanked = autoDismissThanked
        self.onRate = onRate
        self.onNotNow = onNotNow
        self.onAlreadyRated = onAlreadyRated
        self.onDismissThanked = onDismissThanked
    }

    private var isThanked: Bool { prompt.phase == .thanked }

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

    private static let thankedBadgeFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.188, green: 0.820, blue: 0.345, alpha: 0.16)
            : UIColor(red: 0.204, green: 0.780, blue: 0.349, alpha: 0.12)
    })

    /// Hold duration after returning from Apple's 5-star review sheet before gently collapsing away.
    private static let thankedHoldDuration: Duration = .milliseconds(2400)

    private struct AutoDismissKey: Equatable {
        var thanked: Bool
        var active: Bool
        var enabled: Bool
        var turnID: String
    }

    private var autoDismissKey: AutoDismissKey {
        AutoDismissKey(
            thanked: isThanked,
            active: scenePhase == .active,
            enabled: autoDismissThanked,
            turnID: prompt.turnID
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isThanked ? 0 : 11) {
            HStack(alignment: isThanked ? .center : .top, spacing: 10) {
                // Persistent emblem container: star morphs smoothly in place to a green checkmark.
                ZStack {
                    Image(systemName: isThanked ? "checkmark.circle.fill" : "star.fill")
                        .font(.system(size: isThanked ? 15 : 13, weight: .semibold))
                        .foregroundStyle(isThanked ? Color.cmuxMobileSuccess : Self.starTint)
                        .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace.offUp.byLayer))
                }
                .frame(width: 28, height: 28)
                .background(
                    isThanked ? Self.thankedBadgeFill : Self.starBadgeFill,
                    in: .rect(cornerRadius: 8, style: .continuous)
                )
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    if isThanked {
                        Text(String(localized: "mobile.agentChat.rating.thanks", defaultValue: "Thanks for rating cmux", bundle: .module))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .asymmetric(
                                        insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.09)),
                                        removal: .opacity.animation(.easeIn(duration: 0.11))
                                    )
                            )
                            .accessibilityIdentifier("agentChat.ratingPrompt.thanked")
                    } else {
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
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .opacity.animation(.easeOut(duration: 0.20)),
                                    removal: .opacity.animation(.easeIn(duration: 0.11))
                                )
                        )
                    }
                }

                Spacer(minLength: 4)

                Button(action: isThanked ? onDismissThanked : onNotNow) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .padding(.top, isThanked ? -10 : -10)
                .padding(.bottom, isThanked ? -10 : 0)
                .padding(.trailing, -10)
                .accessibilityLabel(String(localized: "mobile.agentChat.rating.dismiss", defaultValue: "Dismiss rating prompt", bundle: .module))
                .accessibilityIdentifier(isThanked ? "agentChat.ratingPrompt.thankedDismiss" : "agentChat.ratingPrompt.dismiss")
            }

            if !isThanked {
                actionRow
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .opacity.animation(.easeOut(duration: 0.20)),
                                removal: .opacity.animation(.easeIn(duration: 0.11))
                            )
                    )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isThanked ? 12 : 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.cmuxMobileCard, in: .rect(cornerRadius: 18, style: .continuous))
        .clipShape(.rect(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 0.5)
        }
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: prompt.phase)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agentChat.ratingPrompt")
        .sensoryFeedback(.impact(weight: .light), trigger: rateTapCount) { _, _ in
            theme.haptics.isEnabled
        }
        .task(id: autoDismissKey) {
            guard autoDismissKey.thanked, autoDismissKey.active, autoDismissKey.enabled else { return }
            try? await Task.sleep(for: Self.thankedHoldDuration)
            guard !Task.isCancelled else { return }
            onDismissThanked()
        }
    }

    private var actionRow: some View {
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

    private func rateButton(fullWidth: Bool) -> some View {
        Button {
            rateTapCount += 1
            withAnimation(.cmuxMobileSmooth.unlessReduceMotion) {
                onRate()
            }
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
