import AppKit
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

/// Meet Chief's card keeps its last frames for one width and backing scale. Its width is capped at 420 pt, so through a
/// live window resize it holds while the Home transcript lays out on every step, and each pass measured every label of
/// the card again with the text system: about 0.3 ms of a 3.4 ms Home step (step-cost, bench Release window drags,
/// 2026-12-02). The kept frames must always be the ones a fresh card measures for the same state.
@MainActor @Suite struct ChiefOnboardingCardFramesTests {
    static func state(_ step: ChiefOnboardingStep, mode: ChiefPermissionMode = .bypass, managed: Bool = false,
                      density: ChiefOnboardingDensity? = .cozy, textSize: Double = 12,
                      writeFailed: Bool = false) -> HomeChiefOnboardingState {
        let index = [ChiefOnboardingStep.meet, .access, .look].firstIndex(of: step) ?? 0
        return HomeChiefOnboardingState(step: step, index: index, count: 3, mode: mode, canChooseMode: !managed,
                                        modeManaged: managed, density: density, textSize: textSize, canShrinkText: true,
                                        canGrowText: true, writeFailed: writeFailed)
    }

    /// The views whose frames the card sets, in a fixed order (two cards compare view by view).
    static func placed(_ card: HomeChiefOnboardingCard) -> [NSView] {
        var views: [NSView] = [card.progress, card.skip, card.title, card.body, card.note, card.status, card.openSettings,
                               card.back, card.primary, card.densityLabel, card.densityTrack, card.textSizeLabel,
                               card.sizeTrack, card.smaller, card.textSize, card.larger]
        views += card.densities.map { $0 as NSView }
        views += card.features.map { $0 as NSView }
        views += card.choices.map { $0 as NSView }
        return views
    }

    /// Each placed view's frame, nil for a hidden one. The card places only the views it shows (each one its own
    /// subview, hidden on its own), so a hidden view keeps whatever frame it last had, and a fresh card's keep their
    /// first ones: two cards agree when they hide the same views and place every shown one alike.
    static func shownFrames(_ card: HomeChiefOnboardingCard) -> [CGRect?] {
        placed(card).map { view -> CGRect? in view.isHidden ? nil : view.frame }
    }

    /// Lays `card` out `width` wide at its own height, as the transcript does.
    static func layOut(_ card: HomeChiefOnboardingCard, width: CGFloat) {
        card.frame = CGRect(x: 0, y: 0, width: width, height: card.height(for: width))
        card.layoutSubtreeIfNeeded()
    }

    @Test func passesAtOneWidthMeasureTheCardOnce() {
        let card = HomeChiefOnboardingCard()
        card.apply(Self.state(.meet))
        _ = card.height(for: 400)
        let measured = card.framesMeasured
        for _ in 0..<20 { _ = card.height(for: 400) }
        Self.layOut(card, width: 400)
        #expect(card.framesMeasured == measured,
                "21 passes at one width measured the card \(card.framesMeasured - measured) more times")
        _ = card.height(for: 380)
        #expect(card.framesMeasured == measured + 1, "a new width measures again")
    }

    /// Whatever the card went through, its height and every view's frame are a fresh card's for the same state.
    @Test func afterEveryChangeTheKeptFramesAreAFreshCardsFrames() {
        let card = HomeChiefOnboardingCard()
        let changes: [(String, (HomeChiefOnboardingCard) -> Void)] = [
            ("meet", { $0.apply(Self.state(.meet)) }),
            ("access", { $0.apply(Self.state(.access)) }),
            ("another mode", { $0.apply(Self.state(.access, mode: .manual)) }),
            ("a failed save", { $0.apply(Self.state(.access, mode: .manual, writeFailed: true)) }),
            ("a managed mode", { $0.apply(Self.state(.access, mode: .manual, managed: true)) }),
            ("look", { $0.apply(Self.state(.look)) }),
            ("a larger interface", { $0.applyScale(1.25) }),
            ("another density and text size", { $0.apply(Self.state(.look, density: .comfortable, textSize: 13)) }),
            ("back to meet", { $0.apply(Self.state(.meet)) }),
            // The card left and came back: its step is built again (``apply(_:)`` drops the frames for any new state).
            ("its step built again", { $0.clear(); $0.apply(Self.state(.meet)) }),
        ]
        for (name, change) in changes {
            Self.layOut(card, width: 400)  // frames kept before the change
            change(card)
            let fresh = HomeChiefOnboardingCard()
            fresh.applyScale(card.scale)
            if let state = card.state { fresh.apply(state) }
            #expect(card.height(for: 400) == fresh.height(for: 400), "after \(name) the card kept an old height")
            Self.layOut(card, width: 400)
            Self.layOut(fresh, width: 400)
            let kept = Self.shownFrames(card), measured = Self.shownFrames(fresh)
            #expect(kept == measured, "after \(name) a shown view kept an old frame, or the cards show different views")
        }
    }
}
