#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Setup's permissions page (T14 prototype, `devswitch.onboarding.permissions`), in the variant its model names.
/// It follows the HIG's Onboarding and Privacy pages: brief and optional, every permission off until the person
/// turns it on, nothing that leads to an iOS alert titled "Allow" (Turn On…, Continue), easy to skip, and each
/// one changeable later in Settings. It never ends setup by itself: `finish` gets what the page wrote.
public struct PermissionsOnboardingPage: View {
    @State private var model: PermissionsOnboardingModel
    @State private var ended = false
    let finish: (PermissionsOnboardingModel.Applied) -> Void

    public init(model: PermissionsOnboardingModel, finish: @escaping (PermissionsOnboardingModel.Applied) -> Void) {
        _model = State(initialValue: model)
        self.finish = finish
    }

    public var body: some View {
        page
            // A page taller than the screen (accessibility text sizes) scrolls: its words stop at the top bar and
            // the status bar instead of running under the time or under Skip. The page's color still fills both.
            .clipped()
            .background(theme.colors.bg.color.ignoresSafeArea())
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("permissions.page.\(model.variant.rawValue)")
            .task { await model.load() }
            #if DEBUG
            // The recorded onboarding demo moves on from here as from setup's notifications page.
            .onChange(of: DemoDirector.shared.serial) { if DemoDirector.shared.command == .setupNotNow { end(model.skip()) } }
            #endif
    }

    @ViewBuilder private var page: some View {
        switch model.variant {
        case .checklist: ChecklistPermissions(model: model, end: end)
        case .cards: CardsPermissions(model: model, end: end)
        case .recommended: RecommendedPermissions(model: model, end: end)
        case .minimal: MinimalPermissions(model: model, end: end)
        }
    }

    /// Once: a second tap mid-push must not move setup on twice.
    private func end(_ applied: PermissionsOnboardingModel.Applied) {
        guard !ended else { return }
        ended = true
        if applied.wrote { theme.haptics.selection() }
        finish(applied)
    }
}

// MARK: - Checklist

/// One page of switches, as iOS Settings lists them, all off; Continue writes what is on.
private struct ChecklistPermissions: View {
    let model: PermissionsOnboardingModel
    let end: (PermissionsOnboardingModel.Applied) -> Void

    var body: some View {
        SetupPage(symbol: "hand.raised", title: "Choose what cmux can do") {
            VStack(spacing: 14) {
                PageLine("Turn on what you want now. cmux asks for anything else when you need it.")
                PermissionGroup(permissions: model.offered) { PermissionSwitchRow(permission: $0, model: model) }
                ChangeLaterNote()
            }
        } actions: {
            PrimaryCapsule(String(localized: "Continue", bundle: .module)) { end(model.apply()) }
                .accessibilityIdentifier("permissions.continue")
        }
    }
}

// MARK: - Cards

/// One card per permission, one decision at a time: Turn On (Turn On… where iOS asks next) or Not Now. Skip
/// leaves with what is on so far.
private struct CardsPermissions: View {
    let model: PermissionsOnboardingModel
    let end: (PermissionsOnboardingModel.Applied) -> Void
    /// An answer is in flight (iOS's alert is up): the card's buttons wait for it.
    @State private var busy = false

    var body: some View {
        ZStack {
            theme.colors.bg.color.ignoresSafeArea()
            if let card = model.currentCard {
                cardPage(card)
                    .id(card)
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                            removal: .move(edge: .leading).combined(with: .opacity)))
            }
        }
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: model.cardIndex)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(String(localized: "Skip", bundle: .module)) { end(model.apply()) }
                    .accessibilityIdentifier("permissions.cards.skip")
            }
        }
        .onChange(of: model.cardsDone) { _, done in if done { end(model.apply()) } }
    }

    private func cardPage(_ card: OnboardingPermission) -> some View {
        SetupPage(title: LocalizedStringKey(card.title)) {
            VStack(spacing: 20) {
                progress
                SetupSymbol(name: card.symbol)
            }
        } content: {
            VStack(spacing: 12) {
                Text(card.why)
                    .font(theme.type.body)
                    .foregroundStyle(theme.colors.label)
                Text(card.details)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360)
        } actions: {
            // Turn On… where iOS shows its alert next (HIG: not "Allow", and say the alert follows).
            PrimaryCapsule(card.isSystem ? String(localized: "mobile.onboarding.permissions.turnOnSystem", defaultValue: "Turn On…", bundle: .module) : String(localized: "Turn On", bundle: .module), isLoading: busy) {
                answer(turnOn: true)
            }
            .accessibilityIdentifier("permissions.cards.turn-on")
            TextCTA(String(localized: "mobile.onboarding.permissions.notNow", defaultValue: "Not Now", bundle: .module)) { answer(turnOn: false) }
                .disabled(busy)
                .accessibilityIdentifier("permissions.cards.not-now")
        }
    }

    /// Where the person is among the cards: the current one a longer dash.
    private var progress: some View {
        HStack(spacing: 6) {
            // visible-only: one dash per permission (four at most), never a growing list.
            ForEach(Array(model.cards.enumerated()), id: \.element) { index, _ in
                Capsule()
                    .fill(index == model.cardIndex ? theme.colors.label.color : theme.colors.label3.color)
                    .frame(width: index == model.cardIndex ? 18 : 7, height: 7)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Step \(model.cardIndex + 1) of \(model.cards.count)", bundle: .module))
        .accessibilityIdentifier("permissions.cards.progress")
    }

    private func answer(turnOn: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            await model.answerCard(turnOn: turnOn)
            busy = false
        }
    }
}

// MARK: - Recommended

/// One button turns on the recommended set, listed on the page with a disclosure each; Customize… shows the
/// switches instead (Continue then writes them); Not Now writes nothing.
private struct RecommendedPermissions: View {
    let model: PermissionsOnboardingModel
    let end: (PermissionsOnboardingModel.Applied) -> Void
    @State private var expanded: Set<OnboardingPermission> = []

    var body: some View {
        SetupPage(symbol: "hand.raised",
                  title: model.customizing ? LocalizedStringKey("Choose what cmux can do") : LocalizedStringKey("Recommended for cmux")) {
            VStack(spacing: 14) {
                if model.customizing {
                    PageLine("Turn on what you want now. cmux asks for anything else when you need it.")
                    PermissionGroup(permissions: model.offered) { PermissionSwitchRow(permission: $0, model: model) }
                } else {
                    PageLine("Use Recommended turns these on. iOS asks about notifications and the local network next.")
                    PermissionGroup(permissions: model.recommendedHere) { row($0) }
                    Button(String(localized: "Customize…", bundle: .module)) {
                        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { model.customizing = true }
                    }
                    .font(theme.type.cta)
                    .foregroundStyle(theme.colors.label)
                    .frame(minHeight: 44)
                    .buttonStyle(.cmuxPressFill)
                    .accessibilityIdentifier("permissions.recommended.customize")
                }
                ChangeLaterNote()
            }
        } actions: {
            if model.customizing {
                PrimaryCapsule(String(localized: "Continue", bundle: .module)) { end(model.apply()) }
                    .accessibilityIdentifier("permissions.continue")
            } else {
                PrimaryCapsule(String(localized: "Use Recommended", bundle: .module), isLoading: model.working) {
                    Task { end(await model.useRecommended()) }
                }
                .accessibilityIdentifier("permissions.recommended.use")
            }
            TextCTA(String(localized: "mobile.onboarding.permissions.notNow", defaultValue: "Not Now", bundle: .module)) { end(model.skip()) }
                .disabled(model.working)
                .accessibilityIdentifier("permissions.recommended.not-now")
        }
    }

    /// A recommended permission: what it is for (or where iOS stands), and its details behind a disclosure.
    private func row(_ permission: OnboardingPermission) -> some View {
        let open = expanded.contains(permission)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(theme.motion.snappy.animation.unlessReduceMotion) {
                    if open { expanded.remove(permission) } else { expanded.insert(permission) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    PermissionLabel(permission: permission, line: model.line(for: permission))
                    Image(systemName: "chevron.down")
                        .font(theme.type.meta.weight(.semibold))
                        .foregroundStyle(theme.colors.label3)
                        .rotationEffect(.degrees(open ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityValue(Text(open ? String(localized: "Details shown", bundle: .module) : String(localized: "Details hidden", bundle: .module)))
            .accessibilityHint(Text("Shows what it turns on", bundle: .module))
            .accessibilityIdentifier("permissions.recommended.details.\(permission.rawValue)")
            if open {
                Text(permission.details)
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
                    .accessibilityIdentifier("permissions.recommended.detail-text.\(permission.rawValue)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - Minimal

/// Says cmux asks in context, with one optional switch: folders on every Mac. Continue writes it; Skip writes nothing.
private struct MinimalPermissions: View {
    let model: PermissionsOnboardingModel
    let end: (PermissionsOnboardingModel.Applied) -> Void

    var body: some View {
        SetupPage(symbol: "hand.raised", title: "cmux asks when it needs to") {
            VStack(spacing: 14) {
                PageLine("Nothing to go through here: cmux asks for each permission the first time you use what needs it. One thing you can turn on now:")
                PermissionGroup(permissions: model.offered) { PermissionSwitchRow(permission: $0, model: model) }
                Text("Optional. You can change it later in Settings.", bundle: .module)
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            PrimaryCapsule(String(localized: "Continue", bundle: .module)) { end(model.apply()) }
                .accessibilityIdentifier("permissions.continue")
            TextCTA(String(localized: "Skip", bundle: .module)) { end(model.skip()) }
                .accessibilityIdentifier("permissions.minimal.skip")
        }
    }
}

// MARK: - Rows

/// The permissions as one grouped block, as iOS Settings groups rows, with hairlines between them.
private struct PermissionGroup<Row: View>: View {
    let permissions: [OnboardingPermission]
    @ViewBuilder let row: (OnboardingPermission) -> Row
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // visible-only: the page's permissions (four at most), never a growing list.
            ForEach(Array(permissions.enumerated()), id: \.element) { index, permission in
                if index > 0 { Divider().padding(.leading, 16) }
                row(permission)
            }
        }
        .frame(maxWidth: 520)
        .background((colorScheme == .dark ? theme.colors.surface : theme.colors.bgGrouped).color,
                    in: .rect(cornerRadius: theme.metrics.groupRadius, style: .continuous))
    }
}

/// A permission as a switch in its row (HIG Toggles: a switch only in a list row, the row saying what it
/// controls). An iOS one shows iOS's alert as it turns on, then reads iOS's answer; once answered, only iOS
/// Settings changes it, so the switch stops taking taps.
private struct PermissionSwitchRow: View {
    let permission: OnboardingPermission
    let model: PermissionsOnboardingModel

    var body: some View {
        Toggle(isOn: Binding(
            get: { model.isOn(permission) },
            set: { on in
                theme.haptics.selection()
                Task { await model.set(permission, on: on) }
            }
        )) {
            PermissionLabel(permission: permission, line: model.line(for: permission))
        }
        .toggleStyle(.cmuxMobileSwitch)
        .disabled(!model.canChange(permission))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityIdentifier("permissions.toggle.\(permission.rawValue)")
    }
}

/// A permission's symbol, title and line. At accessibility sizes the symbol goes, so the words keep the width.
private struct PermissionLabel: View {
    let permission: OnboardingPermission
    let line: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: permission.symbol)
                    .font(theme.type.rowTitle)
                    .foregroundStyle(theme.colors.label)
                    .frame(width: 26)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                UnbrokenText(permission.title)
                    .foregroundStyle(theme.colors.label)
                Text(line)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The line under a page's title.
private struct PageLine: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text, bundle: .module)
            .font(theme.type.rowSubtitle)
            .foregroundStyle(theme.colors.label2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360)
    }
}

/// "You can change these in Settings." under the switches (HIG: changeable later).
private struct ChangeLaterNote: View {
    var body: some View {
        Text("You can change these in Settings.", bundle: .module)
            .font(theme.type.meta)
            .foregroundStyle(theme.colors.label2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("permissions.change-later")
    }
}
#endif
