// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
@testable import CmuxRemoteComputerUse
import Foundation
import Testing

/// iPhone Use's mirroring requests as the worker reads them (IPhoneMirroring.swift).
@Suite struct IPhoneMirroringTests {
    @Test func aMirroringLineCarriesItsRequest() throws {
        let line: [String: Any] = ["type": "iphone-mirroring", "id": 4, "request": ["op": "window", "content": true]]
        guard case .iphoneMirroring(let id, let data) = try #require(WorkerControl(line: line)) else {
            Issue.record("not an iphone-mirroring line")
            return
        }
        #expect(id == 4)
        let request = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(request["op"] as? String == "window")
        #expect(WorkerControl(line: ["type": "iphone-mirroring", "id": 5]) == .unknown(id: 5, type: "iphone-mirroring"))
    }

    @Test func stepsReadFromTheAppsFields() {
        #expect(MirroringEventStep(fields: ["kind": "down", "x": 8, "y": 38.5, "clicks": 2]) == .down(CGPoint(x: 8, y: 38.5), clicks: 2))
        #expect(MirroringEventStep(fields: ["kind": "up", "x": 1, "y": 2]) == .up(CGPoint(x: 1, y: 2), clicks: 1))
        #expect(MirroringEventStep(fields: ["kind": "pause", "ms": 40]) == .pause(milliseconds: 40))
        #expect(MirroringEventStep(fields: ["kind": "key", "code": 0, "flags": 0x20000, "text": "A"])
            == .key(code: 0, flags: 0x20000, text: "A"))
        #expect(MirroringEventStep(fields: ["kind": "key", "code": 36, "flags": 0, "text": NSNull()]) == .key(code: 36, flags: 0, text: nil))
        #expect(MirroringEventStep(fields: ["kind": "menu", "key": "1", "flags": 0x100000]) == .menu(key: "1", flags: 0x100000))
        // Malformed or unbounded steps are refused, so a bad request posts nothing.
        #expect(MirroringEventStep(fields: ["kind": "down", "x": 1]) == nil)
        #expect(MirroringEventStep(fields: ["kind": "pause", "ms": 60000]) == nil)
        #expect(MirroringEventStep(fields: ["kind": "key", "code": 999]) == nil)
        #expect(MirroringEventStep(fields: ["kind": "click", "x": 1, "y": 1]) == nil)
    }

    @Test func aBadRequestIsRefusedBeforeAnythingIsPosted() {
        let mirroring = IPhoneMirroring()
        guard case .failure(let failure) = mirroring.handle(["op": "perform", "steps": [["kind": "down"]]]) else {
            Issue.record("a malformed step was accepted")
            return
        }
        #expect(failure.code == "bad_request")
        guard case .failure(let relative) = mirroring.handle(["op": "screenshot", "path": "shot.png"]) else {
            Issue.record("a relative screenshot path was accepted")
            return
        }
        #expect(relative.code == "bad_request")
    }

    @Test func menuShortcutsMatchAccessibilityModifierBits() {
        #expect(MirroringMenu.axModifiers(CGEventFlags.maskCommand.rawValue) == 0)
        #expect(MirroringMenu.axModifiers(CGEventFlags([.maskCommand, .maskShift]).rawValue) == 1)
        #expect(MirroringMenu.axModifiers(0) == 8)
    }

    @Test func theOpaqueBoxIsThePhoneScreen() {
        // A 10 x 12 window, transparent but for a 6 x 8 screen at (2, 3).
        let box = MirroringWindowCapture.opaqueBounds(alpha: { x, y in (2..<8).contains(x) && (3..<11).contains(y) ? 255 : 0 },
                                                      width: 10, height: 12)
        #expect(box == CGRect(x: 2, y: 3, width: 6, height: 8))
        #expect(MirroringWindowCapture.opaqueBounds(alpha: { _, _ in 0 }, width: 4, height: 4) == nil)
    }
}

/// What the window's prompt asks, from iPhone Mirroring 2.0's own text (2026-12-10, macOS 27).
@Suite struct MirroringPromptTests {
    @Test func promptsReadAsTheStepTheyAsk() {
        #expect(MirroringPrompt.of(texts: [], hasButton: false) == .none)
        #expect(MirroringPrompt.of(texts: ["iPhone in Use", "Lock your iPhone to use iPhone Mirroring."], hasButton: false) == .inUse)
        #expect(MirroringPrompt.of(texts: ["Unlock Your iPhone",
                                           "Follow the instructions on \u{201C}Aziz\u{201D} to unlock and use it on this Mac."],
                                   hasButton: false) == .unlock)
        #expect(MirroringPrompt.of(texts: ["Connect to iPhone"], hasButton: true) == .connect)
        #expect(MirroringPrompt.of(texts: [], hasButton: true) == .connect)
        #expect(MirroringPrompt.of(texts: ["Connecting\u{2026}"], hasButton: false) == .unknown)
        #expect(!MirroringPrompt.unknown.settled && MirroringPrompt.inUse.settled && MirroringPrompt.none.settled)
    }

    @Test func aWindowCarriesItsPromptKind() {
        let state = IPhoneMirroring.WindowState(pid: 1, window: 2, frame: CGRect(x: 0, y: 0, width: 353, height: 778), onScreen: false,
                                                connected: false, prompt: ["iPhone in Use"], promptKind: .inUse)
        #expect(state.fields["prompt_kind"] as? String == "in_use")
    }

    @Test func pausedAndPromptRefusalsHaveTheirOwnCodes() {
        #expect(IPhoneMirroring.Failure.inUse.code == "mirroring_in_use")
        #expect(IPhoneMirroring.Failure.notConnected.code == "mirroring_not_connected")
    }
}

/// A fake app: a clock, whether it runs, and the window it shows; each watcher wake runs the next event.
private final class FakeMirroringApp {
    var clock = Date(timeIntervalSince1970: 0)
    var pid: pid_t?
    var window: IPhoneMirroring.WindowState?
    var starts = 0
    var waits = 0
    /// What happens at each wake (a window appears, its prompt settles); empty: the wait runs to its deadline.
    var events: [(FakeMirroringApp) -> Void] = []
    var startFailure: IPhoneMirroring.Failure?

    static func state(_ kind: MirroringPrompt) -> IPhoneMirroring.WindowState {
        IPhoneMirroring.WindowState(pid: 42, window: 7, frame: CGRect(x: 2727, y: 103, width: 353, height: 778), onScreen: false,
                                    connected: kind == .none, prompt: kind == .none ? [] : ["x"], promptKind: kind)
    }

    final class Watch: MirroringAppWatch {
        let app: FakeMirroringApp
        init(_ app: FakeMirroringApp) { self.app = app }
        func wait(until deadline: Date) {
            app.waits += 1
            if app.events.isEmpty { app.clock = deadline } else { app.events.removeFirst()(app) }
        }
    }

    var launch: MirroringLaunch {
        MirroringLaunch(
            find: { [self] in
                guard pid != nil else { return .failure(.notRunning) }
                return window.map { .success($0) } ?? .failure(.noWindow)
            },
            running: { [self] in pid },
            start: { [self] _ in
                starts += 1
                if let startFailure { return .failure(startFailure) }
                pid = 42
                return .success(42)
            },
            watch: { [self] _ in Watch(self) },
            now: { [self] in clock })
    }
}

/// The `launch` op: starts iPhone Mirroring hidden when it is not running and answers once its window settled.
@Suite struct MirroringLaunchTests {
    @Test func notRunningStartsItAndWaitsForTheWindowToShowThePhone() throws {
        let app = FakeMirroringApp()
        app.events = [
            { $0.clock += 0.4; $0.window = FakeMirroringApp.state(.unknown) }, // the window shows, connecting
            { $0.clock += 1.1; $0.window = FakeMirroringApp.state(.none) }, // the phone's screen
        ]
        let fields = try app.launch.run(timeout: 12).get()
        #expect(app.starts == 1 && app.waits == 2)
        #expect(fields["launched"] as? Bool == true)
        #expect(fields["connected"] as? Bool == true && fields["prompt_kind"] as? String == "none")
        #expect(app.clock == Date(timeIntervalSince1970: 1.5), "answered at the change, not at the deadline")
    }

    @Test func aRunningAppWithAPhoneIsNeverStartedOrWaitedOn() throws {
        let app = FakeMirroringApp()
        app.pid = 42
        app.window = FakeMirroringApp.state(.none)
        let fields = try app.launch.run(timeout: 12).get()
        #expect(app.starts == 0 && app.waits == 0)
        #expect(fields["launched"] as? Bool == false)
    }

    @Test func aSettledPromptAnswersAtOnceForThePersonsStep() throws {
        let app = FakeMirroringApp()
        app.events = [{ $0.window = FakeMirroringApp.state(.inUse) }]
        let fields = try app.launch.run(timeout: 12).get()
        #expect(fields["prompt_kind"] as? String == "in_use" && fields["connected"] as? Bool == false)
        #expect(app.waits == 1)
    }

    @Test func aRunningAppStillConnectingIsWaitedOnNotRelaunched() throws {
        let app = FakeMirroringApp()
        app.pid = 42
        app.window = FakeMirroringApp.state(.unknown)
        app.events = [{ $0.window = FakeMirroringApp.state(.none) }]
        _ = try app.launch.run(timeout: 12).get()
        #expect(app.starts == 0 && app.waits == 1)
    }

    @Test func noWindowByTheDeadlineIsRefused() {
        let app = FakeMirroringApp()
        guard case .failure(let failure) = app.launch.run(timeout: 5) else {
            Issue.record("answered with no window")
            return
        }
        #expect(failure == .noWindow)
        #expect(app.clock == Date(timeIntervalSince1970: 5))
    }

    @Test func aWindowStillConnectingAtTheDeadlineIsAnswered() throws {
        let app = FakeMirroringApp()
        app.events = [{ $0.window = FakeMirroringApp.state(.unknown) }]
        let fields = try app.launch.run(timeout: 5).get()
        #expect(fields["prompt_kind"] as? String == "unknown")
        #expect(app.clock == Date(timeIntervalSince1970: 5))
    }

    @Test func aStartFailureIsPassedOn() {
        let app = FakeMirroringApp()
        app.startFailure = .permission("Accessibility")
        guard case .failure(let failure) = app.launch.run(timeout: 5) else {
            Issue.record("started anyway")
            return
        }
        #expect(failure == .permission("Accessibility"))
        #expect(app.waits == 0)
    }
}
