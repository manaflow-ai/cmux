@testable import CmuxNextAgentPane
import Foundation
import Testing

@Suite struct AgentPaneAgyTerminalRerouteTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func tempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func buildsDirectAgyCommandForShortSafePrompt() throws {
        let staging = try Self.tempDir("agy-reroute-plain")
        defer { try? FileManager.default.removeItem(at: staging) }

        let request = AgentPaneAgyTerminalRerouteRequest(text: "fix the build error", cwd: "/tmp/project")
        let prepared = try AgyTerminalRerouteBuilder.prepare(request, cwd: "/tmp/project", stagingRoot: staging)

        #expect(prepared.attachmentPaths.isEmpty)
        #expect(prepared.addedDirectories.isEmpty)
        #expect(prepared.launcherScriptPath == nil)
        #expect(prepared.shellCommand == "agy --model 'Gemini 4 Neon (High)' --dangerously-skip-permissions -i 'fix the build error'")
        #expect(prepared.shellCommand.utf8.count <= AgentPaneAgyTerminalRerouteRequest.maximumInlineTypedLineBytes)
    }

    @Test func passesExistingImagesAndMaterializesPastedImagesAndTextFiles() throws {
        let root = try Self.tempDir("agy-reroute-files")
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let external = root.appendingPathComponent("external", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)

        let existingImage = external.appendingPathComponent("screenshot.png")
        let workspaceFile = workspace.appendingPathComponent("notes.md")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try pngBytes.write(to: existingImage)
        try Data("hello".utf8).write(to: workspaceFile)

        let request = AgentPaneAgyTerminalRerouteRequest(
            text: "inspect these screenshots",
            cwd: workspace.path,
            attachments: [
                .init(name: "screenshot.png", mimeType: "image/png", path: existingImage.path),
                .init(name: "notes.md", mimeType: "text/markdown", path: workspaceFile.path),
                .init(name: "pasted", mimeType: "image/png", dataBase64: pngBytes.base64EncodedString()),
                .init(name: "run.sh", mimeType: "text/plain", text: "user script"),
                .init(name: ".png", mimeType: "image/png", dataBase64: pngBytes.base64EncodedString()),
            ]
        )

        let prepared = try AgyTerminalRerouteBuilder.prepare(request, cwd: workspace.path, stagingRoot: staging)

        #expect(prepared.attachmentPaths.count == 5)
        #expect(prepared.attachmentPaths[0] == existingImage.standardizedFileURL.path)
        #expect(prepared.attachmentPaths[1] == workspaceFile.standardizedFileURL.path)

        let materializedImage = URL(fileURLWithPath: prepared.attachmentPaths[2])
        #expect(materializedImage.pathExtension == "png")
        #expect(try Data(contentsOf: materializedImage) == pngBytes)

        let materializedScript = URL(fileURLWithPath: prepared.attachmentPaths[3])
        #expect(materializedScript.lastPathComponent != "run.sh")
        #expect(try String(contentsOf: materializedScript, encoding: .utf8) == "user script")

        let dotNamedImage = URL(fileURLWithPath: prepared.attachmentPaths[4])
        #expect(!dotNamedImage.lastPathComponent.hasPrefix("."))
        #expect(dotNamedImage.pathExtension == "png")

        #expect(prepared.addedDirectories.contains(external.standardizedFileURL.path))
        #expect(prepared.addedDirectories.contains(materializedImage.deletingLastPathComponent().standardizedFileURL.path))
        #expect(!prepared.addedDirectories.contains(workspace.standardizedFileURL.path))

        let scriptPath = try #require(prepared.launcherScriptPath)
        #expect(prepared.shellCommand == "/bin/sh '\(scriptPath)'")
        #expect(!AgyTerminalRerouteBuilder.containsUnsafePTYCharacters(prepared.shellCommand))
        let scriptBody = try String(contentsOfFile: scriptPath, encoding: .utf8)
        #expect(scriptBody.contains("rm -f \"$0\""))
        #expect(scriptBody.contains("exec agy --model 'Gemini 4 Neon (High)' --dangerously-skip-permissions"))
        #expect(scriptBody.contains("--add-dir '\(external.standardizedFileURL.path)'"))
        #expect(scriptBody.contains(materializedImage.path))
    }

    @Test func usesLauncherScriptForControlCharsQuotesAndLongLinesUnderMaxCanon() throws {
        let staging = try Self.tempDir("agy-reroute-safety")
        defer { try? FileManager.default.removeItem(at: staging) }

        // Control-character injection attempt (Ctrl-C + Ctrl-U + ESC + NUL)
        let malicious = AgentPaneAgyTerminalRerouteRequest(text: "hello\u{0003}\u{0015}\u{001B}\u{0000}touch /tmp/pwned #")
        let maliciousPrepared = try AgyTerminalRerouteBuilder.prepare(malicious, cwd: nil, stagingRoot: staging)
        #expect(!AgyTerminalRerouteBuilder.containsUnsafePTYCharacters(maliciousPrepared.shellCommand))
        #expect(maliciousPrepared.shellCommand.hasPrefix("/bin/sh '"))
        #expect(maliciousPrepared.shellCommand.utf8.count < 256)
        let maliciousScript = try #require(maliciousPrepared.launcherScriptPath)
        let maliciousBody = try String(contentsOfFile: maliciousScript, encoding: .utf8)
        #expect(!maliciousBody.contains("\0"))
        #expect(maliciousBody.contains("exec agy --model 'Gemini 4 Neon (High)' --dangerously-skip-permissions -i "))

        // Single-quoted apostrophe (fish-safe via /bin/sh launcher)
        let apostrophe = AgentPaneAgyTerminalRerouteRequest(text: "don't break fish shell")
        let apostrophePrepared = try AgyTerminalRerouteBuilder.prepare(apostrophe, cwd: nil, stagingRoot: staging)
        #expect(apostrophePrepared.launcherScriptPath != nil)
        #expect(apostrophePrepared.shellCommand.hasPrefix("/bin/sh '"))

        // Backslash (fish collapses `\\` inside single quotes; /bin/sh keeps it)
        let backslash = AgentPaneAgyTerminalRerouteRequest(text: #"match C:\\Users with \d+"#)
        let backslashPrepared = try AgyTerminalRerouteBuilder.prepare(backslash, cwd: nil, stagingRoot: staging)
        let backslashScript = try #require(backslashPrepared.launcherScriptPath)
        #expect(try String(contentsOfFile: backslashScript, encoding: .utf8).contains(#"-i 'match C:\\Users with \d+'"#))

        // Medium prompt near MAX_CANON (950 bytes > 900-byte typed line cap)
        let longPrompt = String(repeating: "a", count: 950)
        let longPrepared = try AgyTerminalRerouteBuilder.prepare(
            AgentPaneAgyTerminalRerouteRequest(text: longPrompt),
            cwd: nil,
            stagingRoot: staging
        )
        #expect(longPrepared.launcherScriptPath != nil)
        #expect(longPrepared.shellCommand.utf8.count < 256)
        #expect(longPrepared.prompt == longPrompt)
    }

    @Test func addsAttachedFolderItselfInsteadOfParentAndRejectsEmptyUnresolvableAttachment() throws {
        let root = try Self.tempDir("agy-reroute-folder")
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let attachedFolder = root.appendingPathComponent("design-assets", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: attachedFolder, withIntermediateDirectories: true)

        let folderRequest = AgentPaneAgyTerminalRerouteRequest(
            text: "review folder",
            cwd: workspace.path,
            attachments: [.init(name: "design-assets", path: attachedFolder.path)]
        )
        let prepared = try AgyTerminalRerouteBuilder.prepare(folderRequest, cwd: workspace.path, stagingRoot: staging)
        #expect(prepared.addedDirectories == [attachedFolder.standardizedFileURL.path])
        #expect(!prepared.addedDirectories.contains(root.standardizedFileURL.path))

        let emptyMissing = AgentPaneAgyTerminalRerouteRequest(
            text: "   ",
            attachments: [.init(name: "missing.png", mimeType: "image/png", path: "/nonexistent/path/missing.png")]
        )
        #expect(throws: AgyTerminalRerouteError.emptyPrompt) {
            _ = try AgyTerminalRerouteBuilder.prepare(emptyMissing, cwd: workspace.path, stagingRoot: staging)
        }
    }

    @Test func decodesBridgeParamsAndRejectsEmptyPayload() {
        let decoded = AgentPaneAgyTerminalRerouteRequest(
            method: AgentPaneAgyTerminalRerouteRequest.method,
            params: [
                "text": "check this image",
                "cwd": "/tmp/repo",
                "harness": "antigravity",
                "attachments": [
                    ["name": "shot.png", "mimeType": "image/png", "data": "iVBORw0KGgo="],
                ],
            ]
        )
        #expect(decoded?.text == "check this image")
        #expect(decoded?.cwd == "/tmp/repo")
        #expect(decoded?.harness == "antigravity")
        #expect(decoded?.attachments.count == 1)
        #expect(decoded?.attachments[0].dataBase64 == "iVBORw0KGgo=")

        let empty = AgentPaneAgyTerminalRerouteRequest(
            method: AgentPaneAgyTerminalRerouteRequest.method,
            params: ["text": "   ", "attachments": []]
        )
        #expect(empty == nil)
    }

    @Test @MainActor func replyRequiresSettingLocalChatAndHostGesture() async {
        let model = AgentPaneModel(host: NoHost())
        var received: [AgentPaneAgyTerminalRerouteRequest] = []
        model.onRerouteToAgyTerminal = { request in
            received.append(request)
            return true
        }
        let request = AgentPaneAgyTerminalRerouteRequest(text: "hello")

        // Setting off -> disabled
        model.composer.reroutePromptsToAgyTerminal = false
        model.transport.gestures.record()
        let disabled = await request.reply(in: model, userGesture: true)
        #expect((disabled["ok"] as? Bool) == false)
        #expect(((disabled["error"] as? [String: Any])?["code"] as? String) == "disabled")
        #expect(received.isEmpty)

        // Setting on, no host gesture (even with page userGesture: true) -> gestureRequired
        model.composer.reroutePromptsToAgyTerminal = true
        _ = model.transport.gestures.consume()
        let noGesture = await request.reply(in: model, userGesture: true)
        #expect((noGesture["ok"] as? Bool) == false)
        #expect(((noGesture["error"] as? [String: Any])?["code"] as? String) == AgentPaneTransportError.gestureRequired.rawValue)
        #expect(received.isEmpty)

        // Remote chat -> unsupported
        model.remoteChat = true
        model.transport.gestures.record()
        let remote = await request.reply(in: model, userGesture: true)
        #expect((remote["ok"] as? Bool) == false)
        #expect(((remote["error"] as? [String: Any])?["code"] as? String) == "unsupported")
        #expect(received.isEmpty)

        // Local chat + setting on + host gesture -> succeeds
        model.remoteChat = false
        model.transport.gestures.record()
        let ok = await request.reply(in: model, userGesture: false)
        #expect((ok["ok"] as? Bool) == true)
        #expect(received == [request])
    }
}
