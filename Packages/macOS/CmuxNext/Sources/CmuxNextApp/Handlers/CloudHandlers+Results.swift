import AppKit
import CmuxNextActions
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemonService
import Foundation

/// What an action found, for whoever ran it: a person sees `text` in a toast titled `title`;
/// a CLI, MCP, script or remote run gets `text` and `fields` back as `action.run`'s `result`.
struct CloudAnswer {
    var title: String
    var text: String
    var copyable = true
    var fields: [String: ActionResultValue] = [:]
}

extension CloudHandlers {
    static func answer(_ label: String, _ invocation: ActionInvocation, _ context: AppActionContext,
                       pendingAfter: Duration? = nil, pending: [String: ActionResultValue] = [:],
                       _ work: @escaping @MainActor () async throws -> CloudAnswer) {
        guard origin(of: invocation) != .user else {
            return runTracked(label, context) {
                let answer = try await work()
                CloudPresenter.show(answer.title, answer.text, copyable: answer.copyable, in: window(context))
            }
        }
        let logger = context.services.cloud.logger
        result(label, context, pendingAfter: pendingAfter, pending: pending) {
            let answer = try await work()
            logger.info("\(label, privacy: .public): \(answer.text, privacy: .private)")
            return answer.fields.merging(["text": .string(answer.text)]) { field, _ in field }
        }
    }

    static func result(_ label: String, _ context: AppActionContext,
                       pendingAfter: Duration? = nil, pending: [String: ActionResultValue] = [:],
                       _ work: @escaping @MainActor () async throws -> [String: ActionResultValue]) {
        let logger = context.services.cloud.logger
        let captured = context.services.registry.isCapturingWork
        let inner: ActionResultWork = Task { @MainActor in
            do {
                return .success(try await work())
            } catch let failure as ActionFailure {
                if !captured { CloudPresenter.failure(failure, in: window(context)) }
                return .failure(ActionWorkFailure(refusal: failure.isNotFound ? .notFound : .unavailable, reason: failure.message, details: failure.details))
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                if !captured { CloudPresenter.failure(error, in: window(context)) }
                return .failure((error as? ActionWorkFailure).flatMap { $0.code == nil ? nil : $0 } ?? ActionWorkFailure(log: "\(label): \(CloudStrings.errorText(error))", reason: CloudStrings.errorText(error)))
            }
        }
        guard let pendingAfter else { return context.services.registry.track(result: inner) }
        let task: ActionResultWork = Task { @MainActor in
            await inner.firstAnswer(within: pendingAfter) ?? .success(pending.merging(["pending": .bool(true)]) { field, _ in field })
        }
        context.services.registry.track(result: task)
    }
}

/// The app's side of ``CloudHandlerRules``: its words for each refusal key.
extension CloudHandlerRules {
    init() {
        self.init(words: { Self.failure($0) })
    }

    static var unanswered: String {
        String(localized: "cloud.operationUnavailable", defaultValue: "This action is unavailable for this Cloud machine.", bundle: .module.inAppLanguage)
    }

    static func failure(_ said: Said) -> ActionFailure {
        let message = text(said)
        switch said.kind {
        case "not_found": return .notFound(message)
        case "invalid_target": return .invalidTarget(message)
        default: return ActionFailure(message: message)
        }
    }

    static func text(_ said: Said) -> String {
        let first = said.args.first ?? ""
        switch said.key {
        case "text": return first
        case "unavailable": return Self.unanswered
        case "unknownMachine": return CloudStrings.unknownMachine(first)
        case "noMachine": return CloudStrings.noMachine
        case "createDeclined": return CloudStrings.createDeclined
        case "signInFirst": return CloudStrings.signInFirst
        case "diagnosticsAllWell": return CloudStrings.diagnosticsAllWell(first)
        case "noTeams": return CloudStrings.noTeams
        case "noSuchTeam": return CloudStrings.noSuchTeam(first)
        default: return said.args.isEmpty ? Self.unanswered : said.args.joined(separator: " ")
        }
    }
}

extension CloudPresenter {
    /// An error, copyable (the whole text goes to the clipboard on Copy).
    static func failure(_ error: any Error, in window: NSWindow?) {
        show(CloudStrings.failedTitle, CloudStrings.errorText(error), copyable: true, failed: true, in: window)
    }
}
