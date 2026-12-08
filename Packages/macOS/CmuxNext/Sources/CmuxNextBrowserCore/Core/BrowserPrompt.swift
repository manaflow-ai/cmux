public import Foundation
import Observation

/// A pending question from a page: a permission request or a JavaScript
/// dialog. The chrome shows the first pending prompt of the selected tab
/// that no agent holds (`shown(in:)`).
/// A prompt is answered exactly once; closing the tab denies every pending one.
@Observable
public final class BrowserPrompt: Identifiable {
    public let id = UUID()
    public let kind: BrowserPromptKind
    /// Origin shown to the user ("https://meet.example.com").
    public let origin: String
    @ObservationIgnored private var completion: ((BrowserPromptResponse) -> Void)?
    /// An agent drives the tab and was told of this prompt (`dialog.opened`): the agent answers it, so the
    /// person's screen does not show it. Cleared when the agent lets the tab go (its lease ends, or the person
    /// takes over), and the prompt shows to the person. Lawrence, 2026-12-04: an agent's "… wants to open"
    /// prompt waited on his screen while the agent could not see it.
    public var heldForAgent = false

    public init(kind: BrowserPromptKind, origin: String, completion: @escaping (BrowserPromptResponse) -> Void) {
        self.kind = kind
        self.origin = origin
        self.completion = completion
    }

    public var isResolved: Bool { completion == nil }

    /// Answers the prompt. Later calls are ignored.
    public func respond(_ response: BrowserPromptResponse) {
        guard let completion else { return }
        self.completion = nil
        completion(response)
    }

    /// The response used when the prompt is dismissed without an answer.
    public var dismissalResponse: BrowserPromptResponse {
        switch kind {
        // Dismissing these questions leaves the site setting unchanged.
        case .permission(.automaticDownloads), .permission(.clipboard), .permission(.location), .permission(.notifications),
             .permission(.localNetwork), .permission(.loopbackNetwork): .cancel
        case .permission, .screenShareSources: .deny
        case .alert: .accept
        // A tab closed without asking (quit, a replaced page) leaves the page.
        case .beforeUnload: .accept
        case .confirm, .textInput, .credentials, .openExternalApp, .noAppForScheme, .systemCaptureOff, .helperCaptureOff,
             .helperLocationOff, .savePassword, .verificationOffer: .cancel
        }
    }
}

// MARK: - Downloads

extension BrowserPrompt {
    /// An answer to a permission question without the mouse
    /// (`browser.prompt.allow` / `browser.prompt.block`).
    public enum PermissionChoice: Sendable {
        /// Allow, remembered for the site.
        case allow
        /// Block (Never allow), remembered for the site.
        case block
    }

    /// The prompt the person's screen shows: the first that no agent holds.
    public static func shown(in prompts: [BrowserPrompt]) -> BrowserPrompt? {
        prompts.first { !$0.heldForAgent }
    }

    /// Answers the first of `prompts` (the one the prompt bar shows) when it
    /// is a permission question. False when it is not, or none is pending.
    @discardableResult
    public static func answerFirstPermission(_ choice: PermissionChoice, in prompts: [BrowserPrompt]) -> Bool {
        guard let prompt = firstPermission(in: prompts) else { return false }
        prompt.respond(choice == .allow ? .allow : .deny)
        return true
    }

    /// The first of `prompts` when it is an open permission question.
    public static func firstPermission(in prompts: [BrowserPrompt]) -> BrowserPrompt? {
        guard let first = shown(in: prompts), !first.isResolved, case .permission = first.kind else { return nil }
        return first
    }
}
