public import CmuxHomeCore
import CmuxNextHomeModel
import Foundation

/// Meet Chief as rows of the Chief chat's own transcript (``HomeIntroRow``), a pure function of what it shows
/// (``HomeChiefOnboardingState``). There is no view of its own: Chief's greeting is received bubbles, the model
/// pill, the starter prompts, the ways to connect an agent and each setup failure are drawn card rows, and a message
/// held during the startup check is a sent bubble, all in the same virtualized list as the messages. So the first
/// message the person sends is one more row under them, and nothing already on screen moves (user 2026-12-08:
/// "after sending a message, it's like a completely different screen/state... ideally it's the same screen").
///
/// A row keeps its id while its content changes (a pick renames the pill, a retry changes a failure's button), so
/// the list redraws that row in place. The greeting's ids are the client ids its stored messages have
/// (`ChiefWelcome.keepOnboarding`): once the chat keeps the greeting, each bubble is that message, where it stood.
public struct HomeChiefOnboardingRows: Sendable, Equatable {
    /// An element of a card that takes clicks, as its id in the card.
    public enum Target: Sendable, Equatable {
        /// The model pill: the picker opens under the header's name.
        case picker
        /// A starter prompt: it sends itself.
        case starter(Int)
        /// Start on Particle-1.
        case particle
        /// Sign in to, or install, an agent.
        case connect(String)
        /// Copy the prompt that fixes a failure (the failure's id).
        case copyPrompt(String)
        /// Run the startup check again.
        case retry

        var id: String {
            switch self {
            case .picker: "picker"
            case .starter(let index): "starter:\(index)"
            case .particle: "particle"
            case .connect(let harness): "connect:\(harness)"
            case .copyPrompt(let failure): "copy:\(failure)"
            case .retry: "retry"
            }
        }

        init?(id: String) {
            let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
            switch (parts.first, parts.dropFirst().first) {
            case ("picker", nil): self = .picker
            case ("particle", nil): self = .particle
            case ("retry", nil): self = .retry
            case ("starter", let index?): guard let index = Int(index) else { return nil }; self = .starter(index)
            case ("connect", let harness?): self = .connect(harness)
            case ("copy", let failure?): self = .copyPrompt(failure)
            default: return nil
            }
        }
    }

    /// The greeting's ids when the chat can keep it as its first messages: the stored messages' client ids.
    public static let keptPrefix = "chief-onboarding-"
    /// The greeting's ids when the chat already keeps an earlier greeting (Meet Chief opened again): rows only.
    public static let againPrefix = "chief-intro-again-"

    /// What Meet Chief shows.
    public var state: HomeChiefOnboardingState
    /// The greeting's id prefix (``keptPrefix`` or ``againPrefix``).
    public var greetingPrefix = HomeChiefOnboardingRows.keptPrefix
    /// The greeting as it stood when the person's first message went: it no longer follows the engine.
    public var keptGreeting: [String]?
    /// These rows are the ones kept after Meet Chief ended: the check no longer runs for them, so no Retry.
    public var kept = false
    /// The failure whose prompt was just copied: its button says so.
    public var copied: String?
    /// "macOS 27.0 (arm64)", for a failure's facts.
    public var system = ""

    public init(state: HomeChiefOnboardingState) {
        self.state = state
    }

    /// What the rows show under Chief's first two messages.
    public enum Shape: Sendable, Equatable {
        case checking, ready, clean, failed
    }

    public var shape: Shape {
        switch state.setup.phase {
        case .checking: .checking
        case .failed: .failed
        case .ready, .clean: state.needsConnection ? .clean : .ready
        }
    }

    /// The icon name of a harness's mark in the chat's look (``HomeNativeTranscriptView`` draws and registers it).
    public static func icon(_ harness: String, dark: Bool) -> String { "chief.harness.\(harness).\(dark ? "dark" : "light")" }

    /// The rows, top to bottom.
    /// - Parameter dark: The chat's look, for the harness marks.
    public func rows(dark: Bool) -> [HomeIntroRow] {
        var rows: [HomeIntroRow] = []
        let greeting = keptGreeting ?? state.greeting
        for (index, text) in greeting.enumerated() {
            rows.append(HomeIntroRow(id: "\(greetingPrefix)\(index)", content: .text(text)))
        }
        func card(_ id: String, _ elements: [HomeIntroCard.Element], framed: Bool = false, label: String) {
            rows.append(HomeIntroRow(id: "chief-intro-\(id)", content: .card(HomeIntroCard(elements: elements, framed: framed, label: label))))
        }
        switch shape {
        case .checking:
            card("checking", [.caption(HomeChiefOnboardingStrings.checking)], label: HomeChiefOnboardingStrings.checking)
        case .failed:
            break
        case .ready:
            rows.append(HomeIntroRow(id: "chief-intro-change", content: .text(HomeChiefOnboardingStrings.changeHere)))
            let detail = HomeChiefPickerContext(state).detailLine
            card("pill", [.pill(id: Target.picker.id, icon: state.harness.map { Self.icon($0, dark: dark) }, title: state.modelName, detail: detail)],
                 label: HomeChiefOnboardingStrings.pill(model: state.modelName, detail: detail))
            let starters = HomeChiefOnboardingStrings.starters
            card("starters", [.caption(HomeChiefOnboardingStrings.tryAsking),
                              .buttons(starters.enumerated().map { .init(id: Target.starter($0.offset).id, title: $0.element) }, stacked: true)],
                 label: ([HomeChiefOnboardingStrings.tryAsking] + starters).joined(separator: "\n"))
        case .clean:
            var options: [HomeIntroCard.Element] = [
                .option(id: Target.particle.id, icon: Self.icon(HomeChiefOnboardingEngine.particle, dark: dark),
                        title: HomeChiefOnboardingStrings.startParticle, subtitle: HomeChiefOnboardingStrings.particleSubtitle, action: nil,
                        prominent: true),
            ]
            var names = [HomeChiefOnboardingStrings.startParticle]
            for harness in HomeChiefOnboardingEngine.offered.map(\.id) where harness != HomeChiefOnboardingEngine.particle {
                let status = state.setup.connection(harness)?.status ?? .missing
                let name = HomeChiefOnboardingStrings.harnessName(harness)
                options.append(.option(id: Target.connect(harness).id, icon: Self.icon(harness, dark: dark), title: name,
                                       subtitle: HomeChiefOnboardingStrings.preferredModel(harness),
                                       action: HomeChiefOnboardingStrings.status(status), prominent: false))
                names.append(HomeChiefOnboardingStrings.connect(name, status: status))
            }
            card("connect", options, label: ([HomeChiefOnboardingStrings.connectYourOwn] + names).joined(separator: "\n"))
        }
        // Chief runs on an agent that works (Particle-1 picked on a clean Mac too): an agent that is not installed
        // or not signed in is then a choice, not a fault.
        let shown = shape == .ready ? state.setup.failures.filter { $0.kind != .notFound && $0.kind != .signedOut } : state.setup.failures
        for failure in shown {
            let sentence = Self.sentence(failure)
            let facts = failure.facts(system: system)
            var buttons: [HomeIntroCard.Button] = [
                .init(id: Target.copyPrompt(failure.id).id,
                      title: copied == failure.id ? HomeChiefOnboardingStrings.copied : HomeChiefOnboardingStrings.copyFixPrompt, style: .primary),
            ]
            if !kept {
                buttons.append(.init(id: Target.retry.id, title: state.setup.rechecking ? HomeChiefOnboardingStrings.retrying : HomeChiefOnboardingStrings.retry,
                                     isEnabled: !state.setup.rechecking))
            }
            card("failure-\(failure.id)", [.text(sentence), .facts(facts.map { .init(label: "", value: $0) }), .buttons(buttons, stacked: false)],
                 framed: true, label: ([sentence] + facts).joined(separator: "\n"))
        }
        if let held = state.held, !held.isEmpty {
            rows.append(HomeIntroRow(id: "chief-intro-held", content: .sent(held)))
        }
        return rows
    }

    /// The failure's one plain sentence.
    public static func sentence(_ failure: HomeChiefSetupFailure) -> String {
        HomeChiefOnboardingStrings.failure(failure.kind, name: failure.harness.map(HomeChiefOnboardingStrings.harnessName) ?? "")
    }

    /// What a click on `element` of a card asks for; nil for none.
    public func target(_ element: String) -> Target? { Target(id: element) }

    /// The starter prompt at `index`.
    public static func starter(_ index: Int) -> String? {
        let starters = HomeChiefOnboardingStrings.starters
        return starters.indices.contains(index) ? starters[index] : nil
    }
}
