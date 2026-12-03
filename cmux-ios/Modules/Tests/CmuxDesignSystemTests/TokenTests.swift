import SwiftUI
import Testing
@testable import CmuxDesignSystem

/// Spacing, radii, sizes and the list column math.
@MainActor @Suite struct MetricsTests {
    /// Spacing is a 4 pt grid; `xxs` and the three half steps sit halfway between its steps.
    @Test func spacingIsOnTheFourPointGrid() {
        for step in Spacing.all {
            let onGrid = step.value.truncatingRemainder(dividingBy: 4) == 0
            let halfway = step.value.truncatingRemainder(dividingBy: 4) == 2
            #expect(Spacing.halfSteps.contains(step.name) ? halfway : onGrid, "\(step.name) = \(step.value)")
        }
        #expect(Spacing.xxs == 2)
        #expect(Spacing.tight == 6)
        #expect(Spacing.snug == 10)
        #expect(Spacing.roomy == 14)
        #expect(Spacing.all.count == 11)
        #expect(Spacing.all.map(\.value) == Spacing.all.map(\.value).sorted())
        #expect(Set(Spacing.all.map(\.value)).count == Spacing.all.count)
        #expect(Spacing.xl == 20, "the screen's side margin")
    }

    @Test func radiiAreTheAppsOwn() {
        let expected: [String: CGFloat] = [
            "xs": 4, "tag": 6, "press": 8, "avatar": 10, "codeBox": 12, "input": 14, "selectedRow": 14,
            "banner": 18, "card": 20, "composer": 24, "group": 26, "sidebarCard": 44,
        ]
        #expect(Dictionary(uniqueKeysWithValues: Radius.all.map { ($0.name, $0.value) }) == expected)
        #expect(Radius.all.map(\.value) == Radius.all.map(\.value).sorted())
        // A one-line banner's corner is half its height: a capsule.
        #expect(Radius.banner == Sizing.banner / 2)
    }

    @Test func sizesAreTheAppsOwn() {
        let expected: [String: CGFloat] = [
            "touch": 44, "glassSymbol": 17, "floatingAction": 56, "floatingActionGap": 12, "smallCircle": 36,
            "iconAction": 16, "ctaLarge": 52, "ctaBar": 48, "ctaInline": 40, "ctaInlinePadding": 20,
            "ctaCompactPadding": 12, "ctaWelcome": 50, "ctaWelcomeGap": 8, "sidebarCapsule": 48,
            "settingsRow": 52, "settingsIcon": 22, "settingsSymbol": 17, "settingsSymbolMax": 34,
            "disclosureChevron": 13, "listRow": 60, "listRowCompact": 48, "teamRow": 60, "selectedRowInset": 10,
            "avatar": 45, "avatarMax": 64, "accountAvatar": 40, "accountHeaderAvatar": 64, "teamAvatar": 36,
            "teamAvatarSmall": 28, "statusDot": 8, "statusDotMax": 16, "unreadDot": 10, "macDot": 7, "macDotSpacing": 4, "chip": 36, "chipPadding": 14,
            "banner": 36, "input": 52, "codeBox.width": 48, "codeBox.height": 56, "codeBoxGap": 8,
            "composerMinHeight": 96, "composerSideMargin": 12, "emptyStateWidth": 300, "emptyStateSymbol": 28,
            "skeletonTitleBar": 14, "skeletonSubtitleBar": 11, "hairline": 0.5, "selectionStroke": 2,
            "appearanceTile": 64, "versionFooterTop": 28, "sidebarParallax": 40, "cardShadowRadius": 20,
        ]
        let actual = Dictionary(uniqueKeysWithValues: Sizing.all.map { ($0.name, $0.value) })
        #expect(actual == expected)
        #expect(Sizing.macDotLimit == 5)
        #expect(Sizing.cardShadowOpacity == 0.3)
        #expect(Sizing.cardShadowOffset == CGSize(width: -4, height: 0))
    }

    /// Nothing a finger must hit is smaller than 44 pt, or pads out to it.
    @Test func touchTargetsAreAtLeastFortyFour() {
        #expect(Sizing.touch >= 44)
        #expect(Sizing.floatingAction >= Sizing.touch)
        #expect(CapsuleButtonStyle.height(.large) == 52)
        #expect(CapsuleButtonStyle.height(.bar) == 48)
        #expect(CapsuleButtonStyle.height(.inline) == 40)
        #expect(CapsuleButtonStyle.height(.compact) == 40)
    }

    @Test func drawerIsThreeQuartersOfTheScreenWithinBounds() {
        #expect(Sizing.sidebarWidth(forScreenWidth: 320) == 300)
        #expect(Sizing.sidebarWidth(forScreenWidth: 402) == 302)
        #expect(Sizing.sidebarWidth(forScreenWidth: 440) == 330)
        #expect(Sizing.sidebarWidth(forScreenWidth: 600) == 360)
    }

    @MainActor @Test func listColumnsAtTheDefaultTextSize() {
        #expect(ListColumn.plain(.large) == ListColumn(mark: 32, gap: 0))
        #expect(ListColumn.plain(.large).text == 32)
        #expect(ListColumn.grouped(.large) == ListColumn(mark: 22, gap: 14))
        #expect(ListColumn.grouped(.large).text == 36)
        #expect(ListColumn.conversation(.large) == ListColumn(mark: 26 + 45, gap: 12))
        #expect(ListColumn.conversation(.large).text == 83)
        #expect(ListColumn.scaled(32, .large) == 32, "the default size is never scaled")
    }

    @MainActor @Test func listColumnsGrowWithTheTextWithinTheirCaps() {
        let sizes: [DynamicTypeSize] = [.xSmall, .large, .xxxLarge, .accessibility3, .accessibility5]
        let plain = sizes.map { ListColumn.plain($0).mark }
        #expect(plain == plain.sorted(), "the plain gutter grows with the text: \(plain)")
        #expect(plain.last! > plain[1])
        for size in sizes {
            #expect(ListColumn.grouped(size).mark <= 44, "the icon column stops at twice its size")
            #expect(ListColumn.grouped(size).gap == 14)
            #expect((45...64).contains(ListColumn.avatar(size)), "\(size)")
        }
        #expect(ListColumn.grouped(.accessibility5).mark == 44)
        #expect(ListColumn.avatar(.accessibility5) == 64)
    }

    @MainActor @Test func listKindsNameTheirColumns() {
        #expect(ListKind.plain.column(.large) == .plain(.large))
        #expect(ListKind.grouped.column(.large) == .grouped(.large))
        let own = ListColumn(mark: 24, gap: 12)
        #expect(ListKind.fixed(own).column(.accessibility5) == own)
    }

    /// A two-line row is its text block plus its cell insets: the row height the skeleton draws.
    @Test func plainRowAddsUpToTheListRowHeight() {
        let insets = ListRowMetrics.insets
        #expect(insets.top + ListRowMetrics.minHeight + insets.bottom == Sizing.listRow)
        #expect(insets.leading == 0, "a plain row starts at the screen edge; its gutter is the column")
        #expect(insets.trailing == Spacing.xl)
        #expect(ListRowMetrics.compactMinHeight < ListRowMetrics.minHeight)
        #expect(ListRowMetrics.lineSpacing == 3)
        #expect(ListRowMetrics.separatorTrailing == 16)
    }
}

/// Type roles.
@Suite struct TypefaceTests {
    @Test func rolesAreDynamicTypeStyles() {
        #expect(Typeface.screenTitle == Font.headline)
        #expect(Typeface.sidebarTitle == Font.title2.weight(.semibold))
        #expect(Typeface.heroTitle == Font.title.weight(.bold))
        #expect(Typeface.welcomeTitle == Font.title.weight(.semibold), "SF Pro, never a serif")
        #expect(Typeface.wordmark == Font.title2.weight(.semibold))
        #expect(Typeface.sheetTitle == Font.title3.weight(.semibold))
        #expect(Typeface.emptyTitle == Font.headline)
        #expect(Typeface.body == Font.body)
        #expect(Typeface.rowTitle == Font.body)
        #expect(Typeface.rowTitleStrong == Font.body.weight(.semibold))
        #expect(Typeface.rowSubtitle == Font.subheadline)
        #expect(Typeface.meta == Font.footnote)
        #expect(Typeface.sectionHeader == Font.footnote.weight(.semibold))
        #expect(Typeface.chip == Font.subheadline.weight(.medium))
        #expect(Typeface.cta == Font.headline)
        #expect(Typeface.toolRow == Font.subheadline)
        #expect(Typeface.code == Font.system(.footnote, design: .monospaced))
        #expect(Typeface.codeLabel == Font.footnote.weight(.medium))
        #expect(Typeface.diffGutter == Font.system(.caption2, design: .monospaced))
        #expect(Typeface.codeDigit == Font.system(.title2, design: .monospaced).weight(.medium))
        #expect(Typeface.legal == Font.caption2)
        #expect(Typeface.bodyLineSpacing == 6)
    }

    @Test func everyRoleIsInTheCatalogOnce() {
        let names = Typeface.all.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(names.count == 21)
        #expect(Typeface.all.allSatisfy { !$0.use.isEmpty })
    }
}

/// Springs, loops and the shake.
@MainActor @Suite struct MotionTests {
    @Test func springsAreTheAppsOwn() {
        #expect(Motion.snap == Spring(duration: 0.25, bounce: 0))
        #expect(Motion.smooth == Spring(duration: 0.35, bounce: 0))
        #expect(Motion.snappy == Spring(duration: 0.35, bounce: 0.12))
        #expect(Motion.drawer == Spring(duration: 0.42, bounce: 0))
        #expect(Motion.gentle == Spring(duration: 0.5, bounce: 0))
        #expect(Motion.springBack == Spring(duration: 0.3, bounce: 0.3))
        #expect(Motion.all.map(\.name) == ["snap", "smooth", "snappy", "drawer", "gentle", "springBack"])
        #expect(Motion.all.map(\.spring) == [Motion.snap, Motion.smooth, Motion.snappy, Motion.drawer, Motion.gentle, Motion.springBack])
    }

    /// Nothing in the chrome overshoots except what arrives and what rubber-bands.
    @Test func onlyArrivalsAndRubberBandsBounce() {
        for entry in Motion.all {
            let bounces = entry.name == "snappy" || entry.name == "springBack"
            #expect((entry.spring.bounce > 0) == bounces, "\(entry.name)")
            #expect(entry.spring.duration <= 0.5, "\(entry.name)")
        }
    }

    @Test func loopsAndDelays() {
        #expect(Motion.shimmerPeriod == 1.6)
        #expect(Motion.spinnerPeriod == 2)
        #expect(Motion.skeletonDelay == .milliseconds(250))
        #expect(Motion.retryMinimumSpin == .milliseconds(450))
        #expect(Motion.toastDuration == .seconds(3))
        #expect(Motion.staggerStep == 0.05)
        #expect(Motion.bannerEntryOffset == -12)
    }

    @Test func reduceMotionSwapsAMoveForTheSnapCrossfade() {
        #expect(Motion.resolved(Motion.drawer, reduceMotion: true) == Motion.snap.animation)
        #expect(Motion.resolved(Motion.drawer, reduceMotion: false) == Motion.drawer.animation)
    }

    @Test func shakeStartsAndEndsAtRest() {
        #expect(Motion.shakeOffsets == [0, -8, 8, -6, 6, -3, 0])
        #expect(Motion.shakeDuration == 0.4)
        #expect(ShakeEffect.offset(at: 0) == 0)
        #expect(ShakeEffect.offset(at: 1) == 0)
        #expect(ShakeEffect.offset(at: 3) == 0)
        // Half way through the second play: the fourth keyframe.
        #expect(abs(ShakeEffect.offset(at: 1.5) - -6) < 0.001)
        // Between the first two keyframes.
        #expect(abs(ShakeEffect.offset(at: 1.0 / 12) - -4) < 0.001)
        // Never further than the widest keyframe.
        for step in 0...100 {
            #expect(abs(ShakeEffect.offset(at: CGFloat(step) / 100)) <= 8.001)
        }
    }

    @Test func spinnerGeometry() {
        #expect(Spinner.arcLength == 0.72)
        #expect(Spinner.lineWidth(side: 10) == 1.5)
        #expect(Spinner.lineWidth(side: 12) == 1.5)
        #expect(Spinner.lineWidth(side: 20) == 2.5)
        #expect(Spinner.lineWidth(side: 28) == 3.5)
        #expect(Spinner.side(for: .mini) == 10)
        #expect(Spinner.side(for: .small) == 14)
        #expect(Spinner.side(for: .regular) == 20)
        #expect(Spinner.side(for: .large) == 28)
    }

    /// A retry that answers at once still shows its spinner for the minimum time.
    @Test func retryHoldsItsSpinner() async {
        let clock = ContinuousClock()
        let started = clock.now
        await RetryButton.run({}, holdingFor: .milliseconds(80), on: clock)
        #expect(clock.now - started >= .milliseconds(80))
    }

    /// A retry slower than the minimum is not held any longer.
    @Test func slowRetryIsNotHeldLonger() async {
        let clock = ContinuousClock()
        let started = clock.now
        await RetryButton.run({ try? await Task.sleep(for: .milliseconds(60)) }, holdingFor: .milliseconds(10), on: clock)
        let elapsed = clock.now - started
        #expect(elapsed >= .milliseconds(60))
        #expect(elapsed < .milliseconds(600))
    }
}

/// Haptics are gated by the person's switch and by Low Power Mode.
@Suite(.serialized) struct HapticsTests {
    @Test func settingKeyIsTheOneTheAppHasAlwaysWritten() {
        #expect(Haptics.settingKey == "cmuxMobile.settings.hapticsEnabled")
    }

    @Test func theSwitchTurnsHapticsOff() {
        let defaults = UserDefaults.standard
        let before = defaults.object(forKey: Haptics.settingKey)
        defer {
            if let before { defaults.set(before, forKey: Haptics.settingKey) } else { defaults.removeObject(forKey: Haptics.settingKey) }
        }
        defaults.set(false, forKey: Haptics.settingKey)
        #expect(!Haptics.isEnabled)
        // On, and never chosen: on unless the phone saves power.
        defaults.set(true, forKey: Haptics.settingKey)
        #expect(Haptics.isEnabled == !LowPowerMode.isOn)
        defaults.removeObject(forKey: Haptics.settingKey)
        #expect(Haptics.isEnabled == !LowPowerMode.isOn)
    }
}
