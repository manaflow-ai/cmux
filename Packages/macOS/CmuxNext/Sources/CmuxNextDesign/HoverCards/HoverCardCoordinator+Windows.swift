import AppKit

// Hover-card window ownership and the coordinator's window hit tests.
extension HoverCardCoordinator {
    func makePanel(deferred: Bool = true) -> HoverCardPanel {
        let panel = HoverCardPanel(deferred: deferred)
        createdPanels.add(panel)
        return panel
    }

    /// The single-card invariant checked by `debug.desync`. This coordinator owns at most one active
    /// card plus any that are fading out. Its active card agrees with the machine.
    public func singleCardViolations() -> [String] {
        var bad: [String] = []
        let stray = createdPanels.allObjects.filter { candidate in
            candidate !== panel && !retiring.contains { $0 === candidate }
        }
        if !stray.isEmpty { bad.append("\(stray.count) hover card windows are untracked") }
        if retiring.contains(where: \.isShowingCard) { bad.append("a retiring hover card is still showing") }
        let showing = panel?.isShowingCard == true
        if showing, machine.shownTarget == nil, owned == nil { bad.append("a card shows while the machine has none") }
        if owned != nil, machine.shownTarget != nil { bad.append("an owner's card and \(machine.shownTarget?.id.rawValue ?? "-") share the window") }
        if !showing, let shown = machine.shownTarget, panel?.isVisible != true { bad.append("the machine shows \(shown.id) but no card is on screen") }
        return bad
    }

    /// Whether `point` is between the targets of a source in the window on top there (queries WindowServer lazily).
    func bridges(at point: CGPoint) -> Bool {
        guard appIsActive(), hoverCardsEnabled() else { return false }
        var top: Int?
        return sources.values.contains { entry in
            guard let source = entry.source, let window = source.hoverCardWindow,
                  source.hoverCardBridges(at: point) else { return false }
            if top == nil { top = topWindowNumber(at: point) }
            return window.windowNumber == top
        }
    }

    /// The window on top at a screen point, never the card. Asks the window server (a round trip) once per
    /// point and display frame (``topWindowCache``): a burst of relayouts in one frame under a still pointer
    /// reuses the answer; the next frame asks again.
    func topWindowNumber(at point: CGPoint) -> Int {
        let time = now()
        if let cached = topWindowCache, cached.point == point, time - cached.at < Self.topWindowLifetime, time >= cached.at {
            return cached.number
        }
        let number = (WindowPlacement.noActivate ? ownTopWindowNumber(at: point) : nil)
            ?? windowNumberAt?(point) ?? Self.topWindowNumber(at: point, excluding: cardWindowNumbers)
        // Stamped after the round trip, never before it: this cache exists to stop a slow window
        // server from being asked again inside one frame, so timing the frame from before the ask
        // means a slow ask expires its own answer (hq docs/handbook
        // latency-gate-its-own-slowness-switches-off.md).
        topWindowCache = (point, now(), number)
        return number
    }

    /// The front one of this app's windows under a screen point. A
    /// no-activate run (a capture slot) is never frontmost and sits under
    /// other runs' windows, so the system's topmost window there is often
    /// not ours.
    private func ownTopWindowNumber(at point: CGPoint) -> Int? {
        let cards = cardWindowNumbers
        return ownWindows().first { !cards.contains($0.number) && $0.frame.contains(point) }?.number
    }

    /// The card windows: the shown one and any fading out (a card is never the window under the pointer).
    private var cardWindowNumbers: Set<Int> { Set(([panel] + retiring).compactMap { $0?.windowNumber }) }

    private static func topWindowNumber(at point: CGPoint, excluding cards: Set<Int>) -> Int {
        var top = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        // Each step goes below the card found, so at most one step per card window.
        for _ in 0..<cards.count where cards.contains(top) {
            top = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: top)
        }
        return top
    }
}
