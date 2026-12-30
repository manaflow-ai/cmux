import CmuxNextCloud
public import Foundation
public import Observation
import CmuxNextCompat

/// Settings > Accounts > Cloud Environments (plans/cmux-next/cloud-environments-DESIGN.md): the team's
/// environments through the Cloud app server (`cloud.environment.*` on CloudDO), on the cmux-next
/// Cloud path only. Save is a plain mutation; Build and Delete are money and destructive ops, so the
/// person confirms natively first. The list is read on open and on Refresh; nothing polls.
///
/// Settings > Cloud > Default Image (`cloud.defaultImage`, cmux#51731) rebuilds by itself: the image's
/// snapshot goes stale when the base image it was built on is rebaked (its build digest, the design's
/// section 3), as it is when the agents a Cloud machine carries change. A read that finds the Default
/// Image stale builds it again with no confirmation (picking it as the Default Image is the person's
/// ask for it to stay current), once per stale read; any other environment's Build still asks.
///
/// The app passes JSON (`Data`) through its seams, so this type needs no wire or daemon types:
///
/// ```swift
/// let model = CloudEnvironmentsSettings(available: { true },
///     list: { try JSONEncoder().encode(await cloud.appOps("cloud.environment.list", [:], nil, .script)) },
///     save: { args in _ = try await cloud.appOps("cloud.environment.set", try JSONDecoder().decode(JSONValue.self, from: args), UUID().uuidString, .user) },
///     approvedCall: { op, id, confirm in try await cloud.appServerApprovedCall(op, args: ["environment": .string(id)], confirm: confirm) },
///     confirm: { title, body, button in await sheet(title, body, button) })
/// ```
@MainActor @Observable
public final class CloudEnvironmentsSettings {
    /// What `cmux.settings.environments.state` answers.
    public nonisolated struct State: Encodable, Equatable, Sendable {
        /// False on the classic Cloud path or while signed out: the card explains instead.
        public var available = false
        /// The Cloud app server does not serve environments in this version.
        public var unsupported = false
        public var loading = false
        public var environments: [CloudEnvironmentRow] = []
        /// The last refresh's failure.
        public var error: String?
    }

    /// A run's answer: nil error on success and on a declined confirmation.
    public nonisolated struct Result: Encodable, Equatable, Sendable {
        public var error: String?
    }

    /// `cloud.environment.list`'s answer as JSON.
    public typealias List = @MainActor () async throws -> Data
    /// `cloud.environment.set` with these JSON args (a fresh key, origin user).
    public typealias Save = @MainActor (_ args: Data) async throws -> Void
    /// `op` on environment `id` through the approval loop, `confirm` its native confirmation;
    /// false when the person declined (nothing more was sent).
    public typealias ApprovedCall = @MainActor (_ op: String, _ id: String, _ confirm: @escaping @MainActor () async -> Bool) async throws -> Bool
    /// The native confirmation: title, body, button; true only for the person's click.
    public typealias Confirm = @MainActor (_ title: String, _ body: String, _ button: String) async -> Bool

    public private(set) var state = State()
    private let available: @MainActor () -> Bool
    private let list: List
    private let save: Save
    private let approvedCall: ApprovedCall
    private let confirm: Confirm
    private let strings = CloudEnvironmentStrings()

    public init(available: @escaping @MainActor () -> Bool, list: @escaping List, save: @escaping Save,
                approvedCall: @escaping ApprovedCall, confirm: @escaping Confirm) {
        self.available = available
        self.list = list
        self.save = save
        self.approvedCall = approvedCall
        self.confirm = confirm
    }

    /// Runs one gesture, then reads the list again.
    public func run(_ request: CloudEnvironmentsRun) async -> Result {
        guard available() else {
            state = State()
            return request.action == .refresh ? Result() : Result(error: strings.unavailable)
        }
        do {
            switch request.action {
            case .refresh:
                break
            case .save:
                try await save(Self.saveArgs(request))
            case .build, .delete:
                guard let id = request.id else { return Result(error: strings.unknown) }
                let name = state.environments.first { $0.id == id }?.name ?? id
                let build = request.action == .build
                let (title, body, button) = build
                    ? (strings.buildTitle(name), strings.buildBody, strings.buildButton)
                    : (strings.deleteTitle(name), strings.deleteBody, strings.deleteButton)
                let confirm = confirm
                let sent = try await approvedCall(build ? "cloud.environment.build" : "cloud.environment.delete", id) {
                    await confirm(title, body, button)
                }
                if !sent { return Result() }
            }
            try await refresh()
            return Result()
        } catch {
            return Result(error: String(describing: error))
        }
    }

    private func refresh() async throws {
        state.loading = true
        defer { state.loading = false }
        do {
            let answer = try CloudEnvironmentsCodec.decodeList(try await list())
            state = State(available: true, environments: answer)
        } catch let failure as CloudAppOpFailure
            where failure.code == "cmux.cloud.unsupported" || failure.code == "cmux.cloud.unknown_op"
                || failure.message == "cloud.environment.list is not available yet" {
            state = State(unsupported: true)
        } catch {
            state = State(available: true, environments: state.environments, error: String(describing: error))
            throw error
        }
    }

    /// `cloud.environment.set`'s params for a Save: only the fields the page sent; an empty repo clears it.
    static func saveArgs(_ request: CloudEnvironmentsRun) throws -> Data {
        try CloudEnvironmentsCodec.encodeSave(request)
    }
}

private nonisolated enum CloudEnvironmentsCodec {
    private struct ListAnswer: Decodable { var environments: [CloudEnvironmentRow] }

    private struct SaveArgs: Encodable {
        let request: CloudEnvironmentsRun
        private enum CodingKeys: String, CodingKey { case environment, name, repo, env, setupScript = "setup_script" }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(request.id, forKey: .environment)
            try c.encodeIfPresent(request.name, forKey: .name)
            if let repo = request.repo {
                if repo.isEmpty { try c.encodeNil(forKey: .repo) } else { try c.encode(repo, forKey: .repo) }
            }
            try c.encodeIfPresent(request.setupScript, forKey: .setupScript)
            try c.encodeIfPresent(request.env, forKey: .env)
        }
    }

    static func decodeList(_ data: Data) throws -> [CloudEnvironmentRow] {
        try JSONCoders.decode(ListAnswer.self, from: data).environments
    }

    static func encodeSave(_ request: CloudEnvironmentsRun) throws -> Data {
        try JSONCoders.encode(SaveArgs(request: request))
    }
}
