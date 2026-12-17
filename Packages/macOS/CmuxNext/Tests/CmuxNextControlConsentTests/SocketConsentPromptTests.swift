import CmuxNextControl
@testable import CmuxNextControlConsent
import CmuxNextDesign
import Foundation
import Testing

/// cmux's card for the sensitive tier (SocketConsentPrompt): one question at a time, in the order asked; the same
/// program asking for the same thing again waits on the same card; a question no one answers ends; and the card names
/// the program, its script and what it asked for, with an Allow only the person's click answers.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SocketConsentPromptTests {
    static let python = ControlCallerProgram(
        pid: 302, name: "python3", path: "/usr/bin/python3",
        signature: ControlCodeSignature(identifier: "com.apple.python3", teamID: nil, isApple: true, cdhash: "aa", path: "/usr/bin/python3"),
        insideCmux: false, isInterpreter: true, script: "/Users/p/sync.py")

    static func question(_ use: ControlSensitiveUse, _ request: String) throws -> ControlConsentQuestion {
        let identity = try #require(python.identity)
        return ControlConsentQuestion(program: python, identity: identity, use: use, request: request)
    }

    /// A prompt that records what it would show instead of showing a window.
    static func prompt() -> (SocketConsentPrompt, Shown) {
        let prompt = SocketConsentPrompt()
        let shown = Shown()
        prompt.present = { shown.list.append($0) }
        return (prompt, shown)
    }

    final class Shown {
        var list: [ControlConsentQuestion?] = []
    }

    /// Lets the tasks the test started run up to their wait (or until `done`).
    static func settle(_ done: () -> Bool) async {
        for _ in 0..<1000 where !done() { await Task.yield() }
    }

    @Test func theSameQuestionTwiceWaitsOnOneCard() async throws {
        let (prompt, shown) = Self.prompt()
        let token = try Self.question(.accountSignIn, "auth.token")
        let first = Task { await prompt.ask(token) }
        let second = Task { await prompt.ask(token) }
        await Self.settle { false }
        #expect(shown.list == [token])
        #expect(prompt.shown == token)
        prompt.answer(.allowed)
        #expect(await first.value == .allowed)
        #expect(await second.value == .allowed)
        #expect(shown.list == [token, nil])
        #expect(prompt.shown == nil)
    }

    @Test func questionsShowOneAtATimeInTheOrderAsked() async throws {
        let (prompt, shown) = Self.prompt()
        let send = try Self.question(.terminalCommands, "terminal.sendText")
        let token = try Self.question(.accountSignIn, "auth.token")
        let first = Task { await prompt.ask(send) }
        await Self.settle { !shown.list.isEmpty }
        let second = Task { await prompt.ask(token) }
        await Self.settle { false }
        #expect(shown.list == [send])
        prompt.answer(.declined)
        #expect(await first.value == .declined)
        #expect(shown.list == [send, token])
        // An answer meant for another question (a timer that fired late) changes nothing.
        prompt.answer(.timedOut, id: 999)
        #expect(prompt.shown == token)
        prompt.answer(.allowed)
        #expect(await second.value == .allowed)
        #expect(shown.list.last == .some(nil))
    }

    @Test func aQuestionNoOneAnswersEnds() async throws {
        let (prompt, shown) = Self.prompt()
        prompt.lifetime = .milliseconds(20)
        let secrets = try Self.question(.secrets, "cloudDeliverSecrets")
        #expect(await prompt.ask(secrets) == .timedOut)
        #expect(shown.list.last == .some(nil))
    }

    /// The card names the program, the script it runs and the request, says what allowing an interpreter means, and
    /// its Allow is a button only the person's own click presses.
    @Test func theCardNamesTheProgramAndOnlyThePersonAllows() throws {
        let question = try Self.question(.terminalCommands, "terminal.sendText")
        let spec = SocketConsentPrompt.spec(question, icon: nil)
        #expect(spec.title == question.use.title(program: "python3", request: "terminal.sendText"))
        #expect(spec.fields.contains(.code(label: ControlConsentQuestion.programLabel, text: "/usr/bin/python3")))
        #expect(spec.fields.contains(.code(label: ControlConsentQuestion.runningLabel, text: "/Users/p/sync.py")))
        #expect(spec.fields.contains(.code(label: ControlConsentQuestion.requestLabel, text: "terminal.sendText")))
        let interpreter = try #require(question.interpreterLine)
        #expect(spec.lines.contains(interpreter))
        #expect(spec.lines.contains(ControlConsentQuestion.rememberedLine))
        let allow = try #require(spec.buttons.first { $0.id == SocketConsentPrompt.allowID })
        #expect(allow.personOnly && allow.role == .default)
        let dontAllow = try #require(spec.buttons.first { $0.id == SocketConsentPrompt.dontAllowID })
        #expect(!dontAllow.personOnly && dontAllow.role == .cancel)
    }
}
