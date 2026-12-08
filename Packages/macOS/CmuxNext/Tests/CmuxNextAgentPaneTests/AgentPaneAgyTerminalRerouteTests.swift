@testable import CmuxNextAgentPane
import CmuxNextSettings
import Foundation
import Testing

@Suite struct AgentPaneAgyTerminalRerouteTests {
    @Test func decodesRequestAndRegistersBridgeOp() throws {
        #expect(AgentPageOps.methods["chat.rerouteToTerminal"] == "chat.rerouteToTerminal")
        let request = AgentPaneRequest(body: [
            "method": "chat.rerouteToTerminal",
            "params": [
                "text": "check this screenshot",
                "cwd": "/tmp/repo",
                "harness": "antigravity",
                "attachments": [
                    ["name": "shot.png", "mimeType": "image/png", "data": "iVBORw0KGgo="],
                ],
            ],
        ])
        guard case .rerouteToAgyTerminal(let parsed) = request else {
            Issue.record("expected rerouteToAgyTerminal, got \(request)")
            return
        }
        #expect(parsed.text == "check this screenshot")
        #expect(parsed.cwd == "/tmp/repo")
        #expect(parsed.harness == "antigravity")
        #expect(parsed.attachments.count == 1)
        #expect(parsed.attachments[0].name == "shot.png")
        #expect(parsed.attachments[0].dataBase64 == "iVBORw0KGgo=")

        // Empty text and no attachments is refused.
        let empty = AgentPaneRequest(body: [
            "method": "chat.rerouteToTerminal",
            "params": ["text": "   \n  ", "attachments": []],
        ])
        #expect(empty == .unsupported("chat.rerouteToTerminal"))
    }

    @Test func buildsExactAgyCommandForPlainAndQuotedPrompts() throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-test-reroute-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let plain = try AgyTerminalRerouteBuilder.prepare(
            AgentPaneAgyTerminalRerouteRequest(text: "fix the quota bug", cwd: "/tmp/work"),
            cwd: "/tmp/work",
            stagingRoot: staging
        )
        #expect(plain.shellCommand == "agy --model 'Gemini 4 Neon (High)' --dangerously-skip-permissions -i 'fix the quota bug'")
        #expect(plain.attachmentPaths.isEmpty)
        #expect(plain.addedDirectories.isEmpty)

        let quoted = try AgyTerminalRerouteBuilder.prepare(
            AgentPaneAgyTerminalRerouteRequest(text: "don't run $(rm -rf /) `id`", cwd: "/tmp/work"),
            cwd: "/tmp/work",
            stagingRoot: staging
        )
        #expect(quoted.shellCommand == "agy --model 'Gemini 4 Neon (High)' --dangerously-skip-permissions -i 'don'\\''t run $(rm -rf /) `id`'")
    }

    @Test func materializesPastedImagesAndPassesExistingImagePaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-test-reroute-img-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let outside = root.appendingPathComponent("desktop", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let insideImage = workspace.appendingPathComponent("inside.png")
        let outsideImage = outside.appendingPathComponent("outside.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: insideImage)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outsideImage)

        let pastedBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let request = AgentPaneAgyTerminalRerouteRequest(
            text: "inspect these images",
            cwd: workspace.path,
            harness: "antigravity",
            attachments: [
                .init(name: "inside.png", mimeType: "image/png", path: insideImage.path),
                .init(name: "outside.png", mimeType: "image/png", path: outsideImage.path),
                .init(name: "pasted.png", mimeType: "image/png", dataBase64: pastedBytes.base64EncodedString()),
                .init(name: "pasted.png", mimeType: "image/png", dataBase64: pastedBytes.base64EncodedString()),
            ]
        )

        let prepared = try AgyTerminalRerouteBuilder.prepare(request, cwd: workspace.path, stagingRoot: staging)
        #expect(prepared.attachmentPaths.count == 4)
        #expect(prepared.attachmentPaths[0] == insideImage.standardizedFileURL.path)
        #expect(prepared.attachmentPaths[1] == outsideImage.standardizedFileURL.path)

        let materializedFirst = URL(fileURLWithPath: prepared.attachmentPaths[2])
        let materializedSecond = URL(fileURLWithPath: prepared.attachmentPaths[3])
        #expect(materializedFirst.path != materializedSecond.path)
        #expect(materializedFirst.lastPathComponent == "pasted.png")
        #expect(materializedSecond.lastPathComponent == "pasted-2.png")
        #expect(try Data(contentsOf: materializedFirst) == pastedBytes)
        #expect(try Data(contentsOf: materializedSecond) == pastedBytes)

        // Workspace directory is not duplicated in --add-dir; outside + staging directories are added once.
        #expect(!prepared.addedDirectories.contains(workspace.standardizedFileURL.path))
        #expect(prepared.addedDirectories.contains(outside.standardizedFileURL.path))
        #expect(prepared.addedDirectories.contains(materializedFirst.deletingLastPathComponent().standardizedFileURL.path))
        #expect(prepared.prompt.contains("inspect these images"))
        for path in prepared.attachmentPaths {
            #expect(prepared.prompt.contains(path))
            #expect(prepared.shellCommand.contains(path))
        }
        #expect(prepared.shellCommand.contains("--add-dir "))
        #expect(prepared.shellCommand.contains("agy --model 'Gemini 4 Neon (High)' --dangerously-skip-permissions"))
    }

    @Test func imageOnlyPromptWithoutTextStillProducesValidCommand() throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-test-reroute-onlyimg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let bytes = Data("fake-jpeg".utf8)
        let prepared = try AgyTerminalRerouteBuilder.prepare(
            AgentPaneAgyTerminalRerouteRequest(
                text: "   ",
                attachments: [.init(name: "photo", mimeType: "image/jpeg", dataBase64: bytes.base64EncodedString())]
            ),
            cwd: "/tmp",
            stagingRoot: staging
        )
        #expect(prepared.attachmentPaths.count == 1)
        #expect(prepared.attachmentPaths[0].hasSuffix(".jpg"))
        #expect(prepared.prompt.hasPrefix("Attached files (read these files directly):"))
    }

    @Test func longPromptUsesPromptFileSubstitution() throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-test-reroute-long-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let longText = String(repeating: "a", count: 3000)
        let prepared = try AgyTerminalRerouteBuilder.prepare(
            AgentPaneAgyTerminalRerouteRequest(text: longText),
            cwd: "/tmp",
            stagingRoot: staging
        )
        #expect(prepared.shellCommand.contains(#"-i "$(cat '"#))
        #expect(prepared.shellCommand.contains("prompt.txt"))
    }

    @MainActor @Test func modelEnforcesSettingAndUserGesture() async {
        let model = AgentPaneModel(host: MockAgentPaneHost())
        var received: [AgentPaneAgyTerminalRerouteRequest] = []
        model.onRerouteToAgyTerminal = { request in
            received.append(request)
            return true
        }
        let req = AgentPaneRequest.rerouteToAgyTerminal(AgentPaneAgyTerminalRerouteRequest(text: "hello"))

        // Off by default on model -> disabled.
        let disabled = await model.respond(to: req, userGesture: true)
        #expect(disabled["ok"] as? Bool == false)
        #expect(received.isEmpty)

        // Enabled, no gesture -> gesture required.
        model.composer.reroutePromptsToAgyTerminal = true
        let noGesture = await model.respond(to: req, userGesture: false)
        #expect(noGesture["ok"] as? Bool == false)
        #expect(received.isEmpty)

        // Enabled + user gesture -> succeeds and invokes handler.
        let ok = await model.respond(to: req, userGesture: true)
        #expect(ok["ok"] as? Bool == true)
        #expect(received.count == 1)
        #expect(received[0].text == "hello")
        #expect(AgentPaneAgyTerminalRerouteRequest.unusedTabTitle == "UNUSED, moved to agy terminal")
    }
}
