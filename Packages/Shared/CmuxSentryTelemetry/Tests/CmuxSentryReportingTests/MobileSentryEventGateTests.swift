import CmuxSentryScrubbing
import Foundation
import Sentry
import Testing

@testable import CmuxSentryReporting

/// Terminal output, chat text, tokens, emails, Mac names and paths must never be in an event that leaves
/// the phone, wherever the SDK or the app happened to put them.
@Suite struct MobileSentryEventGateTests {
    private let gate = MobileSentryEventGate(scrubber: SentryEventScrubber(scrubber: SentryScrubber(homeDirectory: "/Users/dev")))

    /// Strings that look like what is on the person's screen or in their pockets.
    private static let terminalOutput = "aziz@Azizs-MacBook-Pro cmux % git log --oneline\n9f3c2d1 fix payroll export for acme-corp"
    private static let chatText = "Can you deploy the acme-corp billing service tonight? The password is hunter2hunter2"
    private static let token = "ghp_AbCdEf0123456789AbCdEf0123456789AbCd"
    private static let bearer = "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
    private static let email = "aziz@manaflow.ai"
    private static let macName = "Azizs-MacBook-Pro.local"
    private static let path = "/Users/alice/Development/acme-corp/secrets.env"
    private static let everySecret = [terminalOutput, chatText, token, bearer, email, macName, path, "hunter2hunter2", "acme-corp"]

    private func everything(in event: Event) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: event.serialize(), options: [.sortedKeys, .fragmentsAllowed])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func leakyEvent() -> Event {
        let event = Event(level: .fatal)
        event.message = SentryMessage(formatted: Self.terminalOutput)
        event.transaction = "TerminalView \(Self.path)"
        event.serverName = Self.macName
        event.logger = Self.chatText
        event.tags = ["cmux.config": "AppStore", "workspace": "acme-corp", "access_token": Self.token]
        event.extra = ["terminal": Self.terminalOutput, "chat": Self.chatText, "file": Self.path]
        event.context = [
            "app": ["app_version": "1.2.0", "app_name": "cmux"],
            "device": ["model": "iPhone17,4"],
            "terminal": ["scrollback": Self.terminalOutput],
            "ui": ["view": Self.chatText],
            "mac": ["name": Self.macName],
        ]
        let user = User()
        user.userId = "user_123"
        user.email = Self.email
        user.username = "aziz"
        user.ipAddress = "203.0.113.9"
        event.user = user
        let request = SentryRequest()
        request.url = "https://\(Self.macName)/api?token=\(Self.token)"
        request.headers = ["Authorization": Self.bearer]
        event.request = request
        let exception = Exception(value: "Fatal error: could not decode \(Self.chatText)", type: "NSInvalidArgumentException")
        let mechanism = Mechanism(type: "NSException")
        mechanism.desc = Self.terminalOutput
        mechanism.data = ["NSFilePath": Self.path, "NSLocalizedDescription": Self.chatText]
        mechanism.helpLink = "https://\(Self.macName)/help"
        exception.mechanism = mechanism
        let frame = Frame()
        frame.function = "TerminalSession.write(_:)"
        frame.module = "CmuxMobileTerminal"
        frame.lineNumber = 42
        frame.fileName = "/Users/buildbot/work/cmux/Sources/CmuxMobileTerminal/TerminalSession.swift"
        frame.contextLine = Self.terminalOutput
        frame.preContext = [Self.chatText]
        frame.postContext = [Self.token]
        frame.vars = ["line": Self.terminalOutput]
        let stack = SentryStacktrace(frames: [frame], registers: [:])
        exception.stacktrace = stack
        event.exceptions = [exception]
        let crumb = Breadcrumb(level: .info, category: "ui.click")
        crumb.message = "tapped Send in chat with \(Self.email)"
        let ours = Breadcrumb(level: .error, category: MobileSentryEventGate.breadcrumbCategory)
        ours.message = "link.dial_failed failure"
        ours.data = ["transport": "wireguard"]
        event.breadcrumbs = [crumb, ours]
        return event
    }

    @Test func noFixtureSurvivesAnywhereInTheSerializedEvent() {
        let sent = gate.apply(leakyEvent())
        let text = everything(in: sent)
        for secret in Self.everySecret {
            #expect(!text.contains(secret), "\(secret) is still in the event")
        }
        #expect(!text.contains("hunter2"))
        #expect(!text.contains("alice"))
        #expect(!text.contains("MacBook"))
    }

    @Test func theFieldsThatCarryContentAreGone() {
        let sent = gate.apply(leakyEvent())
        #expect(sent.message == nil)
        #expect(sent.extra == nil)
        #expect(sent.user == nil)
        #expect(sent.request == nil)
        #expect(sent.transaction == nil)
        #expect(sent.serverName == nil)
        #expect(sent.logger == nil)
        let frame = sent.exceptions?.first?.stacktrace?.frames.first
        #expect(frame?.contextLine == nil)
        #expect(frame?.preContext == nil)
        #expect(frame?.postContext == nil)
        #expect(frame?.vars == nil)
        let mechanism = sent.exceptions?.first?.mechanism
        #expect(mechanism?.desc == nil)
        #expect(mechanism?.data == nil)
        #expect(mechanism?.helpLink == nil)
    }

    @Test func onlyTheAppsOwnTagsContextsAndBreadcrumbsStay() {
        let sent = gate.apply(leakyEvent())
        #expect(sent.tags == ["cmux.config": "AppStore"])
        #expect(Set(sent.context?.keys.map { $0 } ?? []) == ["app", "device"])
        #expect(sent.breadcrumbs?.map(\.category) == [MobileSentryEventGate.breadcrumbCategory])
        #expect(sent.breadcrumbs?.first?.message == "link.dial_failed failure")
    }

    @Test func groupingSurvives() {
        let event = leakyEvent()
        event.fingerprint = ["link", "dial_failed"]
        event.releaseName = "cmux-ios@1.2.0+450"
        event.dist = "450"
        event.environment = "nightly"
        let sent = gate.apply(event)
        let exception = sent.exceptions?.first
        #expect(exception?.type == "NSInvalidArgumentException")
        let frame = exception?.stacktrace?.frames.first
        #expect(frame?.function == "TerminalSession.write(_:)")
        #expect(frame?.module == "CmuxMobileTerminal")
        #expect(frame?.lineNumber == 42)
        #expect(sent.fingerprint == ["link", "dial_failed"])
        #expect(sent.releaseName == "cmux-ios@1.2.0+450")
        #expect(sent.dist == "450")
        #expect(sent.environment == "nightly")
        #expect(sent.level == .fatal)
        // The path survives only with its user name redacted.
        #expect(frame?.fileName == "/Users/<redacted>/work/cmux/Sources/CmuxMobileTerminal/TerminalSession.swift")
    }

    @Test(arguments: [
        "Exception 1, Code 1, Subcode 8",
        "Exception 6, Code 0x1, Subcode 0x1a2b3c",
        "App hanging for at least 2000 ms.",
        "App hanging fully blocked for 2.5 seconds.",
        "The OS watchdog terminated your app, possibly because it overused RAM.",
        "The user or the OS watchdog terminated your app while it blocked the main thread for 5 seconds.",
    ])
    func theSdksOwnSentencesAreKept(value: String) {
        let event = Event()
        event.exceptions = [Exception(value: value, type: "X")]
        #expect(gate.apply(event).exceptions?.first?.value == value)
    }

    @Test(arguments: [
        "Fatal error: Index out of range while reading \(MobileSentryEventGateTests.terminalOutput)",
        "App hanging in /Users/alice/Development/acme-corp",
        "App hanging\n\(MobileSentryEventGateTests.chatText)",
        "Exception 1, Code 1, Subcode 8 (payroll)",
        "Could not connect to Azizs-MacBook-Pro.local",
        "",
    ])
    func anyOtherExceptionValueIsWithheld(value: String) {
        let event = Event()
        event.exceptions = [Exception(value: value, type: "X")]
        #expect(gate.apply(event).exceptions?.first?.value == MobileSentryEventGate.withheld)
    }

    @Test func aBreadcrumbIsKeptOnlyWhenItIsOurs() {
        let tap = Breadcrumb(level: .info, category: "ui.click")
        tap.message = "tapped Send"
        #expect(gate.apply(tap) == nil)
        let http = Breadcrumb(level: .info, category: "http")
        http.data = ["url": "https://example.com/?token=\(Self.token)"]
        #expect(gate.apply(http) == nil)
        let ours = Breadcrumb(level: .info, category: MobileSentryEventGate.breadcrumbCategory)
        ours.message = "link.up success"
        ours.data = ["note": "from \(Self.email) at \(Self.path) with \(Self.token)"]
        let kept = gate.apply(ours)
        #expect(kept?.message == "link.up success")
        let data = String(describing: kept?.data ?? [:])
        for secret in [Self.email, Self.token, "alice"] { #expect(!data.contains(secret)) }
    }
}
