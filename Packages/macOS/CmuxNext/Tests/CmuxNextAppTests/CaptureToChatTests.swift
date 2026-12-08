import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDesign
import CmuxNextFocusUI
@testable import CmuxNextSettings
import Foundation
import Testing

/// Capture Screenshot to Chat (`palette.captureScreenshotToChat`) and `chat.capture.toChat`: the
/// catalog offers it as a global key that `app.captureScreenshotGlobalHotKey` gates (off by default),
/// a region over the control socket is refused as person-only, a taken still goes to the chat route as
/// cmux's, an Esc reaches no chat, and the control method answers `{session, path, bytes}`.
@MainActor @Suite(.serialized) struct CaptureToChatTests {
    static let key = Shortcut("s", modifiers: [.control, .option, .command])

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// Records registrations instead of calling Carbon.
    final class Recorder: GlobalHotKeyRegistrar {
        var onPress: ((UInt32) -> Void)?
        var registered: [UInt32: CarbonHotKey] = [:]
        func register(_ hotKey: CarbonHotKey, number: UInt32) -> Bool {
            registered[number] = hotKey
            return true
        }
        func unregister(number: UInt32) { registered[number] = nil }
    }

    @MainActor final class Box {
        var attached: [(urls: [URL], source: String?)] = []
        var picks: [ScreenshotToChat.Pick] = []
        var next: ScreenshotToChat.Outcome = .cancelled
    }

    // MARK: The action and its setting

    @Test func theCatalogOffersItInThePaletteAndAsAGlobalKeyOnCtrlOptCmdS() throws {
        let registry = ActionRegistry.standard()
        let descriptor = try #require(registry.descriptor(for: CaptureToChat.action))
        #expect(descriptor.title == "Capture Screenshot to Chat")
        #expect(descriptor.isGlobalHotKey)
        #expect(descriptor.defaultShortcut == Self.key)
        #expect(descriptor.surfaces.contains(.keyboard), "its own row in Settings > Keyboard Shortcuts")
        #expect(descriptor.isPaletteVisible)
        #expect(descriptor.isPersonOnly, "the screen is the person's: the control socket runs chat.capture.toChat instead")
        #expect(registry.shortcutConflicts().isEmpty, "no other default binding takes Ctrl-Opt-Cmd-S")
        #expect(SystemReservedShortcuts.shared.table[Self.key] == nil)
        #expect(GlobalHotKeyService.captureAction == CaptureToChat.action)
    }

    @Test func theSettingIsOffByDefaultAndReadsABool() {
        #expect(CmuxConfigSnapshot.captureScreenshotGlobalHotKeyDefault == false)
        #expect(CmuxConfigSnapshot.captureScreenshotGlobalHotKeyPath == ["app", "captureScreenshotGlobalHotKey"])
        let on = CmuxConfigSnapshot.captureScreenshotGlobalHotKeyDiagnostics(.object(["app": .object(["captureScreenshotGlobalHotKey": .bool(true)])]))
        #expect(on.isEmpty)
        let wrong = CmuxConfigSnapshot.captureScreenshotGlobalHotKeyDiagnostics(.object(["app": .object(["captureScreenshotGlobalHotKey": .string("yes")])]))
        #expect(wrong.map(\.path) == ["app.captureScreenshotGlobalHotKey"])
        #expect(SettingsSchema.agentRefusedKeys["app.captureScreenshotGlobalHotKey"] == .userOnly)
    }

    @Test func theGlobalKeyRegistersOnlyWhileTheSettingIsOnAndAPressTakesAPicture() async throws {
        let registry = ActionRegistry.standard()
        let box = Box()
        CaptureToChat(take: { box.picks.append($0); return .cancelled }, attach: { box.attached.append(($0, $1)) },
                      session: { _ in nil }, source: "com.cmuxterm.app.next").bind(into: registry)
        #expect(registry.globalHotKeys()[CaptureToChat.action] == [Self.key], "bound: the catalog offers its key")

        var enabled = false
        let recorder = Recorder()
        let service = GlobalHotKeyService(registry: registry, registrar: recorder, layout: { .ansi },
                                          showHideEnabled: { false }, startAgentEnabled: { false }, captureEnabled: { enabled })
        // start(), not apply(): only start() installs the registrar's onPress (#43102 review F1).
        service.start()
        defer { service.stop() }
        let hotKey = try #require(CarbonHotKey(Self.key, layout: .ansi))
        #expect(!recorder.registered.values.contains(hotKey), "off: the key stays other apps'")

        enabled = true
        service.apply()
        let number = try #require(recorder.registered.first(where: { $0.value == hotKey })?.key, "on: Ctrl-Opt-Cmd-S is registered")
        #expect(service.conflicts.isEmpty)
        recorder.onPress?(number)
        try await Self.until { !box.picks.isEmpty }
        #expect(box.picks == [.picker], "a press runs the system's region pick")
        #expect(box.attached.isEmpty, "Esc: nothing goes to a chat")

        enabled = false
        service.apply()
        #expect(!recorder.registered.values.contains(hotKey), "turning it off releases the key")
    }

    // MARK: The route

    @Test func aTakenStillGoesToTheChatRouteAsCmuxsAndAnEscGoesNowhere() async throws {
        let box = Box()
        let file = URL(fileURLWithPath: "/tmp/Screenshot.png")
        box.next = .taken(file, bytes: 12)
        let capture = CaptureToChat(take: { box.picks.append($0); return box.next }, attach: { box.attached.append(($0, $1)) },
                                    session: { _ in "s-1" }, source: "com.cmuxterm.app.next")
        #expect(await capture.run(.picker) == .taken(file, bytes: 12))
        #expect(box.attached.map(\.urls) == [[file]])
        #expect(box.attached.map(\.source) == ["com.cmuxterm.app.next"])

        box.next = .cancelled
        #expect(await capture.run(.picker) == .cancelled)
        box.next = .failed("no grant")
        #expect(await capture.run(.picker) == .failed("no grant"))
        #expect(box.attached.count == 1, "an Esc or a failure reaches no chat")
    }

    @Test func theAppsSourceIsCmuxsOwnBundle() {
        let route = AgentPaneExternalAttach()
        let capture = CaptureToChat(route: route) { _, _ in }
        #expect(capture.source == Bundle.main.bundleIdentifier, "cmux took it: its chip wears cmux's icon")
        #expect(capture.session(URL(fileURLWithPath: "/tmp/Screenshot.png")) == nil, "no chat took files yet")
    }

    @Test func theControlAnswerDoesNotBorrowAnUnrelatedSynchronousDelivery() async throws {
        let old = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "old-session"),
                                             source: .bundled(URL(filePath: "/dev/null"))))
        let target = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "capture-session"),
                                                source: .bundled(URL(filePath: "/dev/null"))))
        let file = URL(fileURLWithPath: "/tmp/capture.png")
        let unrelated = URL(fileURLWithPath: "/tmp/unrelated.png")
        let next: ScreenshotToChat.Outcome = .taken(file, bytes: 12)
        let route = AgentPaneExternalAttach()
        let attachUnrelated = CaptureToChat(take: { _ in next }, attach: { _, _ in
            route.attach([unrelated], claimed: nil, target: old, openChat: { _ in false }, show: { _ in })
        }, session: { route.session(for: $0) }, source: Bundle.main.bundleIdentifier)
        let unrelatedAnswer = try await attachUnrelated.respond(to: [:])
        #expect(unrelatedAnswer["session"] == .null, "an unrelated delivery must not answer the prior chat")

        let attachCapture = CaptureToChat(take: { _ in next }, attach: { urls, _ in
            route.attach(urls, claimed: Bundle.main.bundleIdentifier, target: target,
                         openChat: { _ in false }, show: { _ in })
        }, session: { route.session(for: $0) }, source: Bundle.main.bundleIdentifier)
        let captureAnswer = try await attachCapture.respond(to: [:])
        #expect(captureAnswer["session"] == .string("capture-session"), "the matching delivery is attributed to its chat")
    }

    // MARK: The region argument and the answer

    @Test func aScriptedRegionIsRefusedAsPersonOnlyAndTakesNothing() async throws {
        // cmux#43102 review F1: a region with no pick let any caller of the control socket read other apps'
        // windows with cmux's Screen Recording grant. It is refused before anything is taken.
        let box = Box()
        box.next = .taken(URL(fileURLWithPath: "/tmp/Screenshot.png"), bytes: 12)
        let capture = CaptureToChat(take: { box.picks.append($0); return box.next }, attach: { box.attached.append(($0, $1)) },
                                    session: { _ in "s-1" }, source: "com.cmuxterm.app.next")
        for region: JSONValue in [.array([.number(0), .number(0), .number(640), .number(400)]), .string("0,0,1,1")] {
            await #expect(throws: ControlError.self) { try await capture.respond(to: ["region": region]) }
            do {
                _ = try await capture.respond(to: ["region": region])
            } catch let error as ControlError {
                #expect(error.code == ControlError.personOnly().code)
            }
        }
        #expect(box.picks.isEmpty, "no picture is taken for a refused region")
        #expect(box.attached.isEmpty)

        // No region: the system's pick, where the person chooses what to take.
        #expect(try await capture.respond(to: [:]) == ScreenshotToChat.answer(session: "s-1", file: URL(fileURLWithPath: "/tmp/Screenshot.png"), bytes: 12))
        #expect(try await capture.respond(to: ["region": .null])["path"] == .string("/tmp/Screenshot.png"))
        #expect(box.picks == [.picker, .picker])
    }

    @Test func thePickerUsesTheSharedScreenCaptureArguments() {
        let file = URL(fileURLWithPath: "/tmp/x.png")
        #expect(AgentPaneCapture.arguments(for: .screen, to: file) == ["-i", "-x", "-t", "png", "/tmp/x.png"])
    }

    @Test func theAnswerIsSessionPathAndBytes() {
        let file = URL(fileURLWithPath: "/tmp/Screenshot.png")
        #expect(ScreenshotToChat.answer(session: "s-1", file: file, bytes: 42)
            == .object(["session": .string("s-1"), "path": .string("/tmp/Screenshot.png"), "bytes": .number(42)]))
        #expect(ScreenshotToChat.answer(session: nil, file: file, bytes: 42)["session"] == .null)
    }

    // MARK: Taking the picture (a stub screencapture)

    /// A stub `screencapture` in a fresh folder; it writes its arguments beside itself.
    private static func stub(_ script: String) throws -> (tool: String, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-capture-to-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tool = root.appendingPathComponent("screencapture-stub.sh")
        let record = root.appendingPathComponent("args").path
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(record)'\nfor last; do :; done\n\(script)\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return (tool.path, root)
    }

    private static let grantedAccess = ScreenCaptureAccess(preflight: { true }, request: { true })

    @Test func aTakenPickerImageIsAPNGKeptUnderChatUploads() async throws {
        let stub = try Self.stub("printf 'PNGDATA' > \"$last\"")
        defer { try? FileManager.default.removeItem(at: stub.root) }
        let folders = ChatUploadFolders(root: stub.root.appendingPathComponent("uploads"))
        let outcome = await ScreenshotToChat(folders: folders, executable: stub.tool, access: Self.grantedAccess).take(.picker)
        guard case .taken(let file, let bytes) = outcome else { Issue.record("not taken: \(outcome)"); return }
        #expect(bytes == 7)
        #expect(file.path.hasPrefix(folders.root.path), "kept under Chat Uploads, whose expiry covers it")
        #expect(file.lastPathComponent.hasPrefix("Screenshot ") && file.pathExtension == "png")
        let args = try String(contentsOf: stub.root.appendingPathComponent("args"), encoding: .utf8)
        #expect(args.split(separator: "\n").contains("-i"), "the screenshot capture opens the system picker")
    }

    @Test func anEscLeavesNoFileAndAFailureSaysWhy() async throws {
        let esc = try Self.stub("exit 1")
        defer { try? FileManager.default.removeItem(at: esc.root) }
        let folders = ChatUploadFolders(root: esc.root.appendingPathComponent("uploads"))
        #expect(await ScreenshotToChat(folders: folders, executable: esc.tool, access: Self.grantedAccess).take(.picker) == .cancelled)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folders.root.path)) ?? []
        #expect(left.isEmpty, "no empty upload folder left behind")

        let failed = try Self.stub("echo 'could not create image from rect' >&2; exit 1")
        defer { try? FileManager.default.removeItem(at: failed.root) }
        let outcome = await ScreenshotToChat(folders: folders, executable: failed.tool, access: Self.grantedAccess).take(.picker)
        guard case .failed(let reason) = outcome else { Issue.record("not failed: \(outcome)"); return }
        #expect(reason.contains("could not create image"))
    }

    // MARK: Screen Recording permission (#77123)

    @Test func missingScreenRecordingAsksMacOSAndSkipsSpawningScreencapture() async throws {
        let stub = try Self.stub("printf 'PNGDATA' > \"$last\"")
        defer { try? FileManager.default.removeItem(at: stub.root) }
        let folders = ChatUploadFolders(root: stub.root.appendingPathComponent("uploads"))
        let requested = Mutex(0)
        let access = ScreenCaptureAccess(
            preflight: { false },
            request: { requested.withLock { $0 += 1 }; return false }
        )
        let outcome = await ScreenshotToChat(folders: folders, executable: stub.tool, access: access).take(.picker)
        #expect(outcome == .permissionDenied)
        #expect(requested.withLock { $0 } == 1, "asks macOS for Screen Recording permission before giving up")
        #expect(!FileManager.default.fileExists(atPath: stub.root.appendingPathComponent("args").path),
                "does not launch screencapture when Screen Recording is off")
        #expect(!FileManager.default.fileExists(atPath: folders.root.path),
                "no upload folder created when Screen Recording is off")
    }

    @Test func screenRecordingGrantedDuringRequestProceedsWithCapture() async throws {
        let stub = try Self.stub("printf 'PNGDATA' > \"$last\"")
        defer { try? FileManager.default.removeItem(at: stub.root) }
        let folders = ChatUploadFolders(root: stub.root.appendingPathComponent("uploads"))
        let requested = Mutex(0)
        let access = ScreenCaptureAccess(
            preflight: { false },
            request: { requested.withLock { $0 += 1 }; return true }
        )
        let outcome = await ScreenshotToChat(folders: folders, executable: stub.tool, access: access).take(.picker)
        guard case .taken(_, let bytes) = outcome else { Issue.record("not taken: \(outcome)"); return }
        #expect(bytes == 7)
        #expect(requested.withLock { $0 } == 1)
    }

    @Test func screencaptureFailureAfterRevokedPermissionReportsPermissionDenied() async throws {
        let failed = try Self.stub("echo 'could not create image from rect' >&2; exit 1")
        defer { try? FileManager.default.removeItem(at: failed.root) }
        let folders = ChatUploadFolders(root: failed.root.appendingPathComponent("uploads"))
        let preflightCalls = Mutex(0)
        let access = ScreenCaptureAccess(
            preflight: {
                preflightCalls.withLock { count in
                    count += 1
                    return count == 1
                }
            },
            request: { false }
        )
        let outcome = await ScreenshotToChat(folders: folders, executable: failed.tool, access: access).take(.picker)
        #expect(outcome == .permissionDenied)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folders.root.path)) ?? []
        #expect(left.isEmpty, "no empty upload folder left behind")
    }

    @Test func actionPermissionDeniedShowsActionableNoticeWithoutDuplicateGenericToast() async throws {
        let registry = ActionRegistry.standard()
        var fallbackNotices: [String] = []
        registry.remoteFailureObserver = { _, notice in fallbackNotices.append(notice) }
        var prompted = 0
        let box = Box()
        CaptureToChat(
            take: { box.picks.append($0); return .permissionDenied },
            attach: { box.attached.append(($0, $1)) },
            session: { _ in nil },
            source: "com.cmuxterm.app.next",
            onPermissionDenied: { prompted += 1; return true }
        ).bind(into: registry)

        _ = registry.perform(CaptureToChat.action)
        try await Self.until { prompted == 1 }
        #expect(prompted == 1, "surfaces the actionable Screen Recording prompt")
        #expect(fallbackNotices.isEmpty, "does not stack a generic 'did not apply: The screen capture failed.' toast")
        #expect(box.attached.isEmpty)
    }

    @Test func actionPermissionDeniedFallsBackToPermissionMessageWhenNoWindowShowsToast() async throws {
        let registry = ActionRegistry.standard()
        var fallbackNotices: [String] = []
        registry.remoteFailureObserver = { _, notice in fallbackNotices.append(notice) }
        CaptureToChat(
            take: { _ in .permissionDenied },
            attach: { _, _ in },
            session: { _ in nil },
            source: "com.cmuxterm.app.next",
            onPermissionDenied: { false }
        ).bind(into: registry)

        _ = registry.perform(CaptureToChat.action)
        try await Self.until { !fallbackNotices.isEmpty }
        let notice = try #require(fallbackNotices.first)
        #expect(notice.contains("Screen & System Audio Recording"))
        #expect(!notice.contains(ScreenshotToChat.failedMessage))
    }

    @Test func controlMethodReturnsPermissionDeniedErrorWhenScreenRecordingIsOff() async throws {
        let capture = CaptureToChat(
            take: { _ in .permissionDenied },
            attach: { _, _ in },
            session: { _ in nil },
            source: "com.cmuxterm.app.next"
        )
        do {
            _ = try await capture.respond(to: [:])
            Issue.record("expected permission_denied error")
        } catch let error as ControlError {
            #expect(error.code == "permission_denied")
            #expect(error.message == ScreenshotToChat.permissionDeniedMessage)
        }
    }

    @Test func permissionDeniedToastOffersOpenSystemSettingsAndNeverOffersDontShowAgain() {
        let toast = ScreenshotToChat.permissionDeniedToast()
        #expect(toast.id == ScreenshotToChat.permissionToastID)
        #expect(toast.action?.title == ScreenshotToChat.openSettingsTitle)
        #expect(toast.hasRealAction)
        #expect(!toast.offersNeverShow)
        #expect(toast.tone == .error)
        #expect(toast.message.contains("Screen & System Audio Recording"))
        #expect(toast.message.contains("reopen"))
        #expect(ScreenCaptureAccess.settingsURL?.absoluteString
            == "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    @Test func presentPermissionDeniedShowsActionableToastAndOpensSystemSettings() {
        let toasts = CmuxToastCenter()
        var opened = 0
        let access = ScreenCaptureAccess(preflight: { false }, request: { false }, openSettings: { opened += 1 })
        #expect(!ScreenshotToChat.presentPermissionDenied(in: nil, toasts: toasts, access: access, noActivate: true))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        #expect(ScreenshotToChat.presentPermissionDenied(in: window, toasts: toasts, access: access, noActivate: true))
        #expect(toasts.toasts(in: window).map(\.id) == [ScreenshotToChat.permissionToastID])
        #expect(toasts.runAction(id: ScreenshotToChat.permissionToastID, in: window))
        #expect(opened == 1)
    }

    private static func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
}
