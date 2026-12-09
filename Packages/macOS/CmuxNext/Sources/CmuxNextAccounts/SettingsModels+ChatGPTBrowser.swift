import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import Foundation

struct ChatGPTBrowserState: Equatable {
    struct WrongAccount: Equatable {
        let actual: String
        let expected: String
    }

    var attempt: String?
    var error: String?
    var target: String?
    var wrongAccount: WrongAccount?

    var pageState: JSONValue {
        var object: [String: JSONValue] = [
            "attempt": attempt.map(JSONValue.string) ?? .null,
            "error": error.map(JSONValue.string) ?? .null,
        ]
        if let target { object["target"] = .string(target) }
        if let wrongAccount {
            object["actual"] = .string(wrongAccount.actual)
            object["expected"] = .string(wrongAccount.expected)
        }
        return .object(object)
    }
}

extension SettingsModels {
    /// Continue with ChatGPT: acpmux starts the attempt and its callback listener, OpenAI's sign-in page
    /// opens in cmux's own browser (the person's when there is none), and acpmux's answer is awaited off the main thread
    /// (`chatgpt.wait`, a long poll the loop calls again while pending). `id`: an existing
    /// chatgpt-plan connection to sign in again.
    func connectChatGPT(id: String?, servesCloud: Bool? = nil) async throws -> JSONValue {
        let environment = try await requireDaemonEnvironment()
        if let attempt = chatgptBrowser.attempt { await endAttempt(attempt, environment) }
        let target = id.flatMap { $0.isEmpty ? nil : $0 }
        if servesCloud == true, let target,
           let plan = connections.first(where: { $0["id"]?.stringValue == target && $0["kind"]?.stringValue == "chatgpt-plan" }),
           plan["enabled"] == .bool(false), plan["signedIn"] == .bool(false) {
            var enable: [String: any Sendable] = ["id": target, "enabled": true]
            if let instance = plan["credentialInstance"]?.stringValue { enable["instance"] = instance }
            _ = try await daemon(environment, .accountSet, enable)
        }
        var params: [String: any Sendable] = [:]
        if let target { params["id"] = target }
        let reply: JSONValue
        do {
            reply = try JSONValue.parse(try await daemon(environment, .chatgptBegin, params))
        } catch {
            chatgptBrowser = ChatGPTBrowserState(attempt: nil, error: Self.daemonRefusal(error) ?? "unreachable", target: target)
            throw error
        }
        // Only OpenAI's own sign-in page: the daemon's answer never opens anything else.
        guard let attempt = reply["attempt"]?.stringValue, !attempt.isEmpty,
              let url = reply["url"]?.stringValue.flatMap(URL.init(string:)), url.scheme == "https", url.host == "auth.openai.com",
              url.port == nil, url.user == nil, url.password == nil else {
            // An attempt it did start ends here, with its callback listener.
            if let attempt = reply["attempt"]?.stringValue, !attempt.isEmpty { await endAttempt(attempt, environment) }
            throw PageError(code: "cmux.models.chatgpt_bad_reply", message: "acpmux did not start a ChatGPT sign-in")
        }
        chatgptBrowser = ChatGPTBrowserState(attempt: attempt, error: nil, target: target)
        do {
            try await openSignIn(url, owner: "chatgpt:\(attempt)")
        } catch {
            await endAttempt(attempt, environment)
            finish(attempt, error: nil)
            throw error
        }
        guard chatgptBrowser.attempt == attempt else { return .object([:]) }
        // task-owner: SettingsModels.chatgptTask: one attempt's wait loop; a new attempt or Cancel replaces it.
        replaceChatGPTTask(Task { [weak self] in await self?.awaitChatGPT(attempt, environment) })
        return ["attempt": .string(attempt)]
    }

    /// The wait loop: pending asks again; done reads the connections; failed shows its error. acpmux's
    /// own refusal (`chatgpt.unknown_attempt`, ...) ends it at once with that code; a daemon that does
    /// not answer ends it after ``chatgptFailures`` calls in a row. Either way the attempt is cancelled,
    /// so acpmux's loopback listener closes.
    func awaitChatGPT(_ attempt: String, _ environment: AcpmuxEnvironment) async {
        var failures = 0
        // wakeup-allow: each round awaits acpmux's long poll (up to 25 s); chatgptRounds bounds the attempt
        for _ in 0..<Self.chatgptRounds {
            guard !Task.isCancelled, chatgptBrowser.attempt == attempt else { return }
            let reply: JSONValue
            do {
                reply = try JSONValue.parse(try await daemon(environment, .chatgptWait, ["attempt": attempt]))
                failures = 0
            } catch {
                let refusal = Self.daemonRefusal(error)
                failures += 1
                guard refusal != nil || failures >= Self.chatgptFailures else { continue }
                guard chatgptBrowser.attempt == attempt else { return }
                await endAttempt(attempt, environment)
                return finish(attempt, error: refusal ?? "unreachable")
            }
            guard chatgptBrowser.attempt == attempt else { return }
            switch reply["status"]?.stringValue {
            case "pending":
                continue
            case "done":
                await refresh()
                finish(attempt, error: nil)
                return
            case "cancelled":
                return finish(attempt, error: nil)
            default:
                let code = reply["error"]?.stringValue ?? "failed"
                var wrong: ChatGPTBrowserState.WrongAccount?
                if code == "different_account",
                   let actual = reply["actual"]?.stringValue,
                   let expected = reply["expected"]?.stringValue {
                    wrong = .init(actual: actual, expected: expected)
                }
                return finish(attempt, error: code, wrongAccount: wrong)
            }
        }
        await endAttempt(attempt, environment)
        finish(attempt, error: "timed_out")
    }

    func cancelChatGPT() async {
        guard let attempt = chatgptBrowser.attempt else { return }
        replaceChatGPTTask(nil)
        finish(attempt, error: nil)
        if let environment = await environment() { await endAttempt(attempt, environment) }
    }

    private func endAttempt(_ attempt: String, _ environment: AcpmuxEnvironment) async {
        _ = try? await daemon(environment, .chatgptCancel, ["attempt": attempt])
    }

    private func finish(_ attempt: String, error: String?, wrongAccount: ChatGPTBrowserState.WrongAccount? = nil) {
        guard chatgptBrowser.attempt == attempt else { return }
        let target = error != nil ? chatgptBrowser.target : nil
        chatgptBrowser = ChatGPTBrowserState(attempt: nil, error: error, target: target, wrongAccount: wrongAccount)
        dismissSignInPage?("chatgpt:\(attempt)")
        if let error { onSignInFailed?("codex", error) }
    }
}
