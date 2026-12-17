import AppKit
import CmuxSettings
import Foundation
import SwiftUI
import Testing
@testable import CmuxSettingsUI

// SCRATCH, never to land: renders Settings > App the way SettingsWindowFactory hosts it, with and
// without Try cmux NEXT, into <repo>/visual-capture/*.png for PR #86279's review images.

@MainActor
private final class TryNextCaptureHostActions: SettingsHostActions {
    let tryNext: Bool
    init(tryNext: Bool) { self.tryNext = tryNext }
    func clearBrowserHistory() {}
    func openConfigInExternalEditor() {}
    func sendFeedback() {}
    func sendTestNotification() {}
    func openSystemNotificationSettings() {}
    func restartApp() {}
    func openBrowserImportFlow() {}
    func requestNotificationAuthorization() {}
    func openTerminalConfigWindow() {}
    func openMobilePairingWindow() {}
    func previewNotificationSound(value: String, customFilePath: String) {}
    func browserHistoryEntryCount() -> Int? { nil }
    var canTryCmuxNext: Bool { tryNext }
    func tryCmuxNext() {}
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3))) struct TryCmuxNextVisualCaptureScratch {
    static var outDir: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("visual-capture", isDirectory: true)
    }

    func capture(tryNext: Bool, dark: Bool, name: String) async throws {
        let suiteName = "TryCmuxNextVisualCaptureScratch.\(UUID().uuidString)"
        let runtime = SettingsRuntime(
            catalog: SettingCatalog(),
            userDefaultsStore: UserDefaultsSettingsStore(defaults: UserDefaults(suiteName: suiteName)!),
            jsonStore: JSONConfigStore(
                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
            ),
            secretStore: SecretFileStore(
                baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            ),
            errorLog: SettingsErrorLog(),
            hostActions: TryNextCaptureHostActions(tryNext: tryNext)
        )
        let root = SettingsWindowRoot(runtime: runtime, initialSection: .app)
        let hosting = NSHostingController(rootView: root.defaultAppStorage(UserDefaults(suiteName: suiteName)!))
        let window = NSWindow(contentViewController: hosting)
        window.styleMask.insert(.fullSizeContentView)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(NSSize(width: 820, height: 620))
        window.setFrameOrigin(NSPoint(x: 80, y: 80))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        // Scratch capture only: let SwiftUI mount the section and settle before the snapshot.
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
        }
        let view = try #require(window.contentView)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(at: Self.outDir, withIntermediateDirectories: true)
        try data.write(to: Self.outDir.appendingPathComponent("\(name).png"))
    }

    @Test func captureSettingsAppTryCmuxNext() async throws {
        try await capture(tryNext: true, dark: true, name: "after-try-cmux-next-dark")
        try await capture(tryNext: true, dark: false, name: "after-try-cmux-next-light")
        try await capture(tryNext: false, dark: true, name: "before-no-card-dark")
        try await capture(tryNext: false, dark: false, name: "before-no-card-light")
    }
}
