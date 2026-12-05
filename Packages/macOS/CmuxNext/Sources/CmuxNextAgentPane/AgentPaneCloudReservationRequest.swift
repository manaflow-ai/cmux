public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation
import os

/// Transparent native envelope; shared web owns compose lifetime and Rust owns the API calls.
public nonisolated struct AgentPaneCloudReservationRequest: Equatable, Sendable {
    public static let methods: Set<String> = ["cloud.reserve", "cloud.releaseReservation", "cloud.prepareCompose"]
    public let release: Bool
    /// `cloud.prepareCompose` (cloudComposeReservation.ts `prepare`): what the compose's Send would start with, once
    /// its machine is reserved, so the App copies the folder there and warms the agent before the Send
    /// (``Prep``). Never forwarded to Rust's reservation call: the App's own prep does the work.
    public let prep: Prep?
    static let prepFields: Set<String> = ["cwd", "harness", "model", "mode", "effort", "account"]
    /// What a compose's Send would start with on Cloud (cloudComposeReservation.ts `CloudPrepIntent`): an absolute Mac
    /// folder and the agent, model, mode, level and account the composer's chips drew.
    public nonisolated struct Prep: Equatable, Sendable {
        public let cwd: String
        public let harness: String?
        public let model: String?
        public let mode: String?
        public let effort: String?
        public let account: String?

        /// The page's intent, checked: an absolute folder of at most 4096 characters, each other field a short name.
        init?(_ object: [String: Any]) {
            let name: (String) -> String?? = { key in
                guard let value = object[key] else { return .some(nil) }
                guard let text = value as? String, !text.isEmpty, text.count <= 128, !text.contains("\0") else { return nil }
                return .some(text)
            }
            guard let cwd = object["cwd"] as? String, cwd.hasPrefix("/"), cwd.count <= 4096, !cwd.contains("\0"),
                  let harness = name("harness"), let model = name("model"), let mode = name("mode"),
                  let effort = name("effort"), let account = name("account") else { return nil }
            (self.cwd, self.harness, self.model, self.mode, self.effort, self.account) = (cwd, harness, model, mode, effort, account)
        }
    }
    public let params: JSONValue
    public let composeKey: String?
    /// The page's empty local chat the compose's Send would replace (webviews App.tsx `emptyLocalChat`, the
    /// same id `cloud.startChat` sends as `replacesChat`): the pane reserves for it only while it shows that
    /// chat (``AgentPaneModel/reserveReplaces(_:)``). Nil: a compose with no chat. Never forwarded to Rust.
    public let replacesChat: String?
    /// The page asks at its composer's open, with no gesture (cloudComposeReservation.ts `opened`): the pane
    /// takes it only under ``AgentPaneCloudLeaseOnOpenFlag`` (``AgentPaneModel/takeCloudOpenLease(_:)``). Never forwarded to Rust.
    public let atOpen: Bool
    /// The page reserves for Auto (AutoCloud) picked on its New Tab page, not Cloud (cloudComposeReservation.ts
    /// `auto`): only the log line says so. Never forwarded to Rust.
    public let auto: Bool

    init?(method: String, params: [String: Any]?) {
        var object = params ?? [:]
        let replaces = object.removeValue(forKey: "replacesChat")
        let atOpen = object.removeValue(forKey: "atOpen")
        let auto = object.removeValue(forKey: "auto")
        if let atOpen, !(atOpen is Bool) { return nil }
        if let auto, !(auto is Bool) { return nil }
        if let replaces, !((replaces as? String).map { !$0.isEmpty && $0.count <= 128 } ?? false) { return nil }
        if method == "cloud.prepareCompose" {
            let fields = object.filter { $0.key != "composeKey" }
            guard let prep = Prep(fields), fields.keys.allSatisfy({ Self.prepFields.contains($0) }) else { return nil }
            self.prep = prep
            object = object.filter { $0.key == "composeKey" }
        } else {
            prep = nil
        }
        guard Self.methods.contains(method),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let params = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        release = method == "cloud.releaseReservation"
        self.params = params
        composeKey = params["composeKey"]?.stringValue
        replacesChat = replaces as? String
        self.atOpen = atOpen as? Bool ?? false
        self.auto = auto as? Bool ?? false
    }

    /// Instance-owned gate limiting speculative `atOpen` reserves to one in flight at a time across panes:
    /// two New Tab panes opening simultaneously otherwise race the platform's per-user warm pool and stall
    /// ~33 s on `reservation.unavailable`.
    @MainActor
    public final class OpenLeaseGate {
        private var inFlight = false
        public init() {}
        func tryBegin() -> Bool {
            guard !inFlight else { return false }
            inFlight = true
            return true
        }
        func end() { inFlight = false }
    }

    /// Supplies only the native client's trusted platform and human-session credentials to Rust. `install` is the
    /// install token: Rust names the reservation in its team, the one the machine list reads and the spare warm uses.
    /// `reserved`: told the machine a reserve answered, so its login copy starts on that exact machine.
    @MainActor
    public func run(allowed: Bool, binary: URL?, configuration: CloudConfiguration, auth: CloudAuth,
                    openLeaseGate: OpenLeaseGate? = nil,
                    install: () async throws -> String?, reserved: (@MainActor (String) -> Void)? = nil) async -> [String: Any] {
        guard allowed, let binary, let platform = configuration.artifactsAPIBaseURL() else {
            return AgentPaneReply.failure(code: "cloud_disabled", message: "cloud_disabled")
        }
        let gatedOpen = atOpen && !release && openLeaseGate != nil
        if gatedOpen {
            guard openLeaseGate?.tryBegin() == true else {
                Self.log.notice("cloud reserve at open: skipped (another open reserve is already in flight)")
                return AgentPaneReply.failure(code: "unavailable_now", message: "unavailable_now")
            }
        }
        defer { if gatedOpen { openLeaseGate?.end() } }
        // One line as it begins and one as it ends, with its time and outcome: a Send waits on the reserve
        // (cloudComposeReservation.ts), and a slow one used to leave nothing at all in the app log.
        let verb = release ? "release" : (atOpen ? "reserve at open" : "reserve") + (auto ? " for auto" : "")
        let began = ContinuousClock.now
        Self.log.notice("cloud \(verb, privacy: .public): begin")
        let reply = await call(binary: binary, platform: platform, auth: auth, install: install, reserved: reserved)
        let ms = Int((ContinuousClock.now - began) / .milliseconds(1))
        let outcome = reply["ok"] as? Bool == true ? "ok" : ((reply["error"] as? [String: Any])?["code"] as? String ?? "failed")
        Self.log.notice("cloud \(verb, privacy: .public): end \(ms, privacy: .public) ms \(outcome, privacy: .public)")
        return reply
    }

    nonisolated static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")

    @MainActor
    private func call(binary: URL, platform: URL, auth: CloudAuth, install: () async throws -> String?,
                      reserved: (@MainActor (String) -> Void)?) async -> [String: Any] {
        do {
            let data = try JSONEncoder().encode(params)
            var object = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            object["platform"] = platform.absoluteString
            let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let token = try await auth.tokens().access
            let answer = try await CloudMoveCLI(binary: binary).startChatReservation(
                release: release, request: String(decoding: payload, as: UTF8.self), access: token, install: try await install())
            let reply = try JSONSerialization.jsonObject(with: answer) as? [String: Any] ?? [:]
            guard reply["ok"] as? Bool == true else {
                // Rust emits only its fixed error codes; provider messages never reach the page.
                let code = reply["error_code"] as? String ?? "unavailable"
                return AgentPaneReply.failure(code: code, message: code)
            }
            if !release, let reserved, let machine = CloudMoveCLI.reservedMachine(reply) { reserved(machine) }
            return AgentPaneReply.success(reply)
        } catch {
            return AgentPaneReply.failure(code: "unavailable", message: "unavailable")
        }
    }
}

extension AgentPaneModel {
    /// A reserve for the pane's empty local chat (``AgentPaneCloudReservationRequest/replacesChat``), taken under
    /// the checks `cloud.startChat` applies to a start replacing that chat (``AgentPaneHandOff``'s `cloudChecked`
    /// and `held`): a Cloud start runner, a chat on this Mac, the pane showing that very chat, and no start or open
    /// of another chat out in it (a harness switch), whose session would replace the chat the reserve names.
    func reserveReplaces(_ chat: String?) -> Bool {
        guard let chat, chat == sessionId, onCloudStartChat != nil, !chatIsElsewhere else { return false }
        return transport.replacements.admits(replacingOpened: true)
    }
}

/// A compose's Send as it would go now (`cloud.prepareCompose`), checked by the pane that holds the compose's
/// reservation: its folder passed the Send's own folder check (``AgentPaneCloudStart/checkedFolder(_:home:)``) and is
/// the person's pick on this pane or the tab's own, so it is a folder the Send itself could copy without asking more.
/// The App copies it to the reserved machine and warms the agent there (CloudComposePrepLedger), and the Send adopts both.
public nonisolated struct AgentPaneCloudComposePrep: Equatable, Sendable {
    public let composeKey: String
    /// The chat's folder, as the check resolved it.
    public let folder: String
    /// The folder the copy uploads (the Git working copy holding ``folder``, else ``folder``).
    public let uploadRoot: String
    public let harness: String?
    public let model: String?
    public let mode: String?
    public let effort: String?
    public let account: String?

    public init(composeKey: String, folder: String, uploadRoot: String, harness: String? = nil, model: String? = nil,
                mode: String? = nil, effort: String? = nil, account: String? = nil) {
        (self.composeKey, self.folder, self.uploadRoot) = (composeKey, folder, uploadRoot)
        (self.harness, self.model, self.mode, self.effort, self.account) = (harness, model, mode, effort, account)
    }
}

extension AgentPaneModel {
    /// `cloud.prepareCompose` for `composeKey`: only the reservation this pane holds, before its Send, and only a
    /// folder the Send itself could copy with no further ask (the person's pick on this pane, or the tab's own).
    /// Reserves nothing and needs no gesture: the machine is the compose's already.
    func cloudComposePrep(_ prep: AgentPaneCloudReservationRequest.Prep, composeKey: String) async -> [String: Any] {
        let busy = AgentPaneReply.failure(code: "unavailable_now", message: "unavailable_now")
        guard ownsUnsentCloudReservation(composeKey), let onCloudComposePrep else { return busy }
        guard case .success(let checked) = await AgentPaneCloudStart.checkedFolder(prep.cwd, home: transport.homeFolder) else { return busy }
        let picked = composerFolder.map { $0 == prep.cwd || $0 == checked.folder } ?? false
        let roots = transport.roots(), home = transport.homeFolder, root = checked.root
        var own = picked
        if !own { own = await Task.detached(priority: .utility) { AgentPaneCloudStart.isTabsOwn(root, roots: roots, home: home) }.value }
        // Rechecked after the disk reads: the Send may have taken the key meanwhile.
        guard own, ownsUnsentCloudReservation(composeKey) else { return busy }
        onCloudComposePrep(.init(composeKey: composeKey, folder: checked.folder, uploadRoot: checked.root, harness: prep.harness,
                                 model: prep.model, mode: prep.mode, effort: prep.effort, account: prep.account))
        return AgentPaneReply.success()
    }
}
