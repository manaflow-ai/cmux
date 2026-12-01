import Foundation

/// The person's inputs to the Chief's computer (Chief computer take-over), sent one at a time in
/// order by a single consumer. While one is on its way, the next ones wait here and coalesce: a
/// scroll in the same direction adds to the waiting scroll, consecutive typed text joins, and a
/// double-click replaces the single click it grew from. ``drop()`` forgets every waiting input at
/// once (Give Back, the tab closing) and hands back the one in flight, so Give Back can follow it;
/// the queue then takes no input until ``resume()`` (the person drives again).
@MainActor
final class HomeChiefComputerInputQueue {
    /// The most steps one scroll input moves (Rust `computer_input::MAX_SCROLL`).
    static let maxScroll = 30

    /// Sends one input; nil sends nothing.
    var send: ((HomeChiefComputerInput) async throws -> Void)?
    /// An input the computer refused while it was still wanted (no ``drop()`` since it was queued).
    var failed: () -> Void = {}
    /// Inputs waiting for the one in flight (tests).
    private(set) var waiting: [HomeChiefComputerInput] = []
    /// The input on its way, if any.
    private(set) var inFlight: Task<Void, Never>?
    /// Dropped and not resumed: new inputs are ignored.
    private(set) var held = false
    /// Bumped by ``drop()``: a send from an older generation says nothing when it fails.
    private var generation = 0

    /// `input` clamped to what one input may carry (a scroll moves 1...30 steps): Rust
    /// `chief_settings.computerInputClamp`; without the rules, `input` as it is.
    static func clamped(_ input: HomeChiefComputerInput) -> HomeChiefComputerInput {
        nonisolated struct Request: Encodable { let input: HomeChiefComputerInput }
        return (try? ChiefHomeRules.rule("chief_settings.computerInputClamp", Request(input: input))) ?? input
    }

    /// `next` folded into `last` (the input waiting before it), or nil when both must go: Rust
    /// `chief_settings.computerInputCoalesce` (a scroll in the same direction adds up to ``maxScroll``,
    /// typed text joins, a double-click replaces the click it grew from); without the rules, both go.
    static func coalesce(_ last: HomeChiefComputerInput, _ next: HomeChiefComputerInput) -> HomeChiefComputerInput? {
        nonisolated struct Request: Encodable { let last: HomeChiefComputerInput; let next: HomeChiefComputerInput }
        let merged: HomeChiefComputerInput?? = try? ChiefHomeRules.rule("chief_settings.computerInputCoalesce", Request(last: last, next: next))
        return merged ?? nil
    }

    /// Queues `input` after the ones before it and starts sending when nothing is on its way.
    func enqueue(_ input: HomeChiefComputerInput) {
        guard send != nil, !held else { return }
        let input = Self.clamped(input)
        if let last = waiting.last, let merged = Self.coalesce(last, input) {
            waiting[waiting.count - 1] = merged
        } else {
            // A double-click whose first press already left the queue still goes with its full count:
            // each input is its own round trip to the computer, longer than a double-click interval, so
            // only a count-2 click arrives as a double-click (the first press reads as a click before it).
            waiting.append(input)
        }
        pump()
    }

    /// Forgets every waiting input and returns the one in flight (await it to act after it). A
    /// refusal of that input says nothing now: the person no longer wants it sent.
    @discardableResult
    func drop() -> Task<Void, Never>? {
        generation += 1
        held = true
        waiting.removeAll()
        return inFlight
    }

    /// Takes inputs again after ``drop()``.
    func resume() {
        held = false
    }

    /// ``drop()``, and stops waiting for the input in flight (the profile closed).
    func cancel() {
        drop()?.cancel()
        inFlight = nil
    }

    private func pump() {
        guard inFlight == nil, !waiting.isEmpty, let send else { return }
        let input = waiting.removeFirst()
        let generation = generation
        // task-owner: the one input on its way; the queue's single consumer starts the next when it ends
        inFlight = Task { [weak self] in
            do {
                try await send(input)
            } catch {
                if let self, !Task.isCancelled, self.generation == generation { self.failed() }
            }
            guard let self, !Task.isCancelled else { return }
            self.inFlight = nil
            self.pump()
        }
    }
}
