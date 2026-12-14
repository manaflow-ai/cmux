import Foundation
@testable import CmuxNextUpdater
import Testing

/// Component-hash manifest computation, fail-closed classification, and exact byte-for-byte
/// parity with `scripts/cmux-next/component-hash-manifest.py`.
@Suite(.serialized) struct UpdateComponentManifestTests {
    static func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "UpdateComponentManifestTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func makeFakeApp(in root: URL, build: String = "1001") throws -> URL {
        let app = root.appending(path: "cmux NIGHTLY.app", directoryHint: .isDirectory)
        let files: [String: String] = [
            "Contents/MacOS/cmux": "macho-launcher-v1",
            "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp": "swift-framework-v1",
            "Contents/Frameworks/libcmux_app_ffi.dylib": "rust-ffi-v1",
            "Contents/Resources/Assets.car": "assets-v1",
            "Contents/Resources/bin/cmux": "acpmux-multicall-v1",
            "Contents/Resources/bin/ghostty": "ghostty-v1",
            "Contents/Resources/bin/daemon-capabilities.json": "{\"schema\":1}\n",
            "Contents/Resources/CmuxNext_CmuxNextDesign.bundle/Contents/Resources/tokens.json": "{\"ok\":true}\n",
            "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/index.html": "<html>pages-v1</html>",
            "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/web-abi.json": "{\"abi\":5}\n",
            "Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/index.html": "<html>pane-v1</html>",
            "Contents/Resources/CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity/index.html": "<html>activity-v1</html>",
            "Contents/Resources/markdown-viewer/webviews-app/index.html": "<html>viewer-v1</html>",
            "Contents/_CodeSignature/CodeResources": "sig-v1",
        ]
        for (rel, body) in files {
            let file = app.appending(path: rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(body.utf8).write(to: file)
        }
        try FileManager.default.createSymbolicLink(
            atPath: app.appending(path: "Contents/Resources/bin/acpmux").path,
            withDestinationPath: "cmux"
        )
        try FileManager.default.createSymbolicLink(
            atPath: app.appending(path: "Contents/Resources/bin/cmux-tui").path,
            withDestinationPath: "cmux"
        )
        try FileManager.default.createSymbolicLink(
            atPath: app.appending(path: "Contents/Resources/bin/cmux-cloud-v2-bridge").path,
            withDestinationPath: "cmux"
        )
        try FileManager.default.createSymbolicLink(
            atPath: app.appending(path: "Contents/Frameworks/CmuxNextApp.framework/Versions/Current").path,
            withDestinationPath: "A"
        )
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleVersion": build, "CFBundleShortVersionString": "0.99.0"],
            format: .xml,
            options: 0
        )
        try plistData.write(to: app.appending(path: "Contents/Info.plist"))
        return app
    }

    @Test func classifiesAllFiveRuntimeLayerOutcomes() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }

        let installedApp = try Self.makeFakeApp(in: root.appending(path: "installed"), build: "1001")
        let installed = try UpdateComponentManifest.compute(forAppBundle: installedApp)
        #expect(installed.hasValidDigests)
        #expect(installed.build == "1001")

        // 1. Unchanged (Info.plist build number & _CodeSignature differ, runtime layers identical).
        let sameApp = try Self.makeFakeApp(in: root.appending(path: "same"), build: "1002")
        try Data("sig-v2".utf8).write(to: sameApp.appending(path: "Contents/_CodeSignature/CodeResources"))
        let sameDiff = UpdateComponentDiff.classify(
            installed: installed,
            incoming: try UpdateComponentManifest.compute(forAppBundle: sameApp)
        )
        #expect(sameDiff.kind == .unchanged)
        #expect(!sameDiff.requiresAppRestart)

        // 2. Webviews-only.
        let webApp = try Self.makeFakeApp(in: root.appending(path: "web"), build: "1003")
        try Data("<html>pages-v2</html>".utf8).write(
            to: webApp.appending(path: "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/index.html")
        )
        let webDiff = UpdateComponentDiff.classify(
            installed: installed,
            incoming: try UpdateComponentManifest.compute(forAppBundle: webApp)
        )
        #expect(webDiff.kind == .webviewsOnly)
        #expect(!webDiff.requiresAppRestart)
        #expect(webDiff.canHotSwapWebviews)
        #expect(!webDiff.nativeChanged && webDiff.webviewsChanged && !webDiff.daemonChanged)

        // 3. Daemon-only (acpmux/cmux multicall binary changed).
        let daemonApp = try Self.makeFakeApp(in: root.appending(path: "daemon"), build: "1004")
        try Data("acpmux-multicall-v2".utf8).write(to: daemonApp.appending(path: "Contents/Resources/bin/cmux"))
        let daemonDiff = UpdateComponentDiff.classify(
            installed: installed,
            incoming: try UpdateComponentManifest.compute(forAppBundle: daemonApp)
        )
        #expect(daemonDiff.kind == .daemonOnly)
        #expect(!daemonDiff.requiresAppRestart)
        #expect(!daemonDiff.canHotSwapWebviews)
        #expect(!daemonDiff.nativeChanged && !daemonDiff.webviewsChanged && daemonDiff.daemonChanged)

        // 4. Webviews + daemon.
        let bothApp = try Self.makeFakeApp(in: root.appending(path: "both"), build: "1005")
        try Data("acpmux-multicall-v2".utf8).write(to: bothApp.appending(path: "Contents/Resources/bin/cmux"))
        try Data("<html>viewer-v2</html>".utf8).write(to: bothApp.appending(path: "Contents/Resources/markdown-viewer/webviews-app/index.html"))
        let bothDiff = UpdateComponentDiff.classify(
            installed: installed,
            incoming: try UpdateComponentManifest.compute(forAppBundle: bothApp)
        )
        #expect(bothDiff.kind == .webviewsAndDaemon)
        #expect(!bothDiff.requiresAppRestart)
        #expect(bothDiff.canHotSwapWebviews)

        // 5. Native Swift framework or Ghostty change forces full restart.
        let nativeApp = try Self.makeFakeApp(in: root.appending(path: "native"), build: "1006")
        try Data("swift-framework-v2".utf8).write(
            to: nativeApp.appending(path: "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp")
        )
        let nativeDiff = UpdateComponentDiff.classify(
            installed: installed,
            incoming: try UpdateComponentManifest.compute(forAppBundle: nativeApp)
        )
        #expect(nativeDiff.kind == .fullRestartRequired)
        #expect(nativeDiff.requiresAppRestart)
        #expect(nativeDiff.nativeChanged)
    }

    @Test func failsClosedOnUnverifiedSignatureMissingOrInvalidManifest() throws {
        let valid = UpdateComponentManifest(
            build: "1001",
            nativeAppSHA256: String(repeating: "a", count: 64),
            webviewsBundleSHA256: String(repeating: "b", count: 64),
            acpmuxBinSHA256: String(repeating: "c", count: 64)
        )
        #expect(UpdateComponentDiff.classify(installed: valid, incoming: valid, signatureVerified: false).kind == .fullRestartRequired)
        #expect(UpdateComponentDiff.classify(installed: valid, incoming: nil).kind == .fullRestartRequired)
        #expect(UpdateComponentDiff.classify(installed: nil, incoming: valid).kind == .fullRestartRequired)

        var badSchema = valid
        badSchema.schema = 2
        #expect(UpdateComponentDiff.classify(installed: valid, incoming: badSchema).kind == .fullRestartRequired)

        var badDigest = valid
        badDigest.nativeAppSHA256 = "not-hex"
        #expect(UpdateComponentDiff.classify(installed: valid, incoming: badDigest).kind == .fullRestartRequired)
    }

    @Test func refusesSymlinksInWebviewsAndEscapingAcpmuxSymlink() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }

        let webSym = try Self.makeFakeApp(in: root.appending(path: "web-sym"))
        try FileManager.default.createSymbolicLink(
            atPath: webSym.appending(path: "Contents/Resources/markdown-viewer/webviews-app/escape.html").path,
            withDestinationPath: "/etc/hosts"
        )
        #expect(throws: UpdateComponentManifest.ManifestError.symlinkNotAllowed("Contents/Resources/markdown-viewer/webviews-app/escape.html")) {
            _ = try UpdateComponentManifest.compute(forAppBundle: webSym)
        }

        let binSym = try Self.makeFakeApp(in: root.appending(path: "bin-sym"))
        let acpmux = binSym.appending(path: "Contents/Resources/bin/acpmux")
        try FileManager.default.removeItem(at: acpmux)
        try FileManager.default.createSymbolicLink(atPath: acpmux.path, withDestinationPath: "/bin/sh")
        #expect(throws: UpdateComponentManifest.ManifestError.symlinkEscape("Contents/Resources/bin/acpmux")) {
            _ = try UpdateComponentManifest.compute(forAppBundle: binSym)
        }
    }

    @Test func swiftHashesMatchPythonScriptByteForByte() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try Self.makeFakeApp(in: root.appending(path: "parity"), build: "4242")
        let swiftManifest = try UpdateComponentManifest.compute(forAppBundle: app)

        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appending(path: "../../../../../scripts/cmux-next/component-hash-manifest.py")
            .standardizedFileURL
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, "generate", "--app", app.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let pythonManifest = try JSONDecoder().decode(UpdateComponentManifest.self, from: data)
        #expect(swiftManifest == pythonManifest)
    }
}
