import AppKit
@testable import CmuxNextApp
import CmuxNextActions
import CmuxNextDesign
import CmuxNextPages
@testable import CmuxNextSettings
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// Settings > Notifications > Volume applies at once (https://github.com/manaflow-ai/cmux/issues/66101:
/// "when i adjust the volume it doesn't quite work for some reason live. it waits until the next
/// time"). The slider's drag (a preview, never written) reaches the sound player and a sound still
/// playing, leaving the preview restores the saved volume, and the release's write plays a short
/// preview at the new volume.
@MainActor @Suite(.serialized) struct NotificationSoundLiveVolumeTests {
    static let gesture = PageCallContext(page: "cmux.settings", userGesture: true)

    @MainActor final class Recorder: NotificationSoundPlaying {
        var played: [(name: String, volume: Double)] = []
        var retuned: [(old: Double, new: Double)] = []
        func play(_ name: String, volume: Double, banner: Bool) { played.append((name, volume)) }
        func retune(from old: Double, to new: Double) { retuned.append((old, new)) }
    }

    /// The sound actions' App host; Volume's preview reads none of it.
    @MainActor final class Host: NotificationSoundHost {
        var soundPreferences = NotificationPreferences()
        func applySoundPreferences(_ sounds: NotificationSoundPreferences) {}
        func writeSoundSetting(_ path: [String], _ value: CmuxNextSettings.JSONValue?, by writer: SettingWriter) async -> ActionWorkFailure? { nil }
        func soundWorkspace(_ invocation: ActionInvocation) throws -> String { "" }
        func soundGroup(_ invocation: ActionInvocation) throws -> NotificationSoundScope.Group { throw CancellationError() }
        func soundGroups(ofWorkspace id: String) -> [NotificationSoundScope.Group] { [] }
        var soundAgentKinds: [String] { [] }
        var soundAnchorWindow: NSWindow? { nil }
        var soundWork: BackgroundWork { BackgroundWork() }
        func soundRefusal(_ error: any Error) -> String { "" }
    }

    struct Harness {
        let settings: SettingsController
        let service: NotificationCenterService
        let page: SettingsPageProvider
        let recorder: Recorder
        let url: URL
        var file: String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        func tearDown() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    func make(_ json: String) async throws -> Harness {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-live-volume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        let recorder = Recorder()
        let service = NotificationCenterService()
        service.soundGate = NotificationSoundGate(player: recorder)
        service.follow(settings)
        let page = SettingsPageProvider(settings: settings)
        page.sounds = NotificationSoundImport(host: Host(), gate: service.soundGate)
        return Harness(settings: settings, service: service, page: page, recorder: recorder, url: url)
    }

    private func settle(_ done: () -> Bool) async {
        for _ in 0..<2_000 where !done() { await Task.yield() }
    }

    @Test func theVolumeSlidersDragReachesThePlayerBeforeTheWrite() async throws {
        let harness = try await make(#"{"notifications": {"sound": "Glass", "sounds": {"volume": 0.8}}}"#)
        defer { harness.tearDown() }
        await settle { harness.service.soundGate.volume == 0.8 }
        #expect(harness.service.soundGate.volume == 0.8)

        _ = try await harness.page.call("cmux.settings.preview", params: ["key": "notifications.sounds.volume", "value": 0.3],
                                        context: Self.gesture)
        await settle { harness.service.soundGate.volume == 0.3 }
        #expect(harness.service.preferences.sounds.volume == 0.3, "the drag applies to the next sound before the release")
        #expect(harness.service.soundGate.volume == 0.3)
        #expect(harness.recorder.retuned.last.map { [$0.old, $0.new] } == [0.8, 0.3], "a sound still playing follows the drag")
        #expect(!harness.file.contains("0.3"), "a preview writes nothing")
        #expect(harness.recorder.played.isEmpty, "the drag itself plays nothing")

        _ = try await harness.page.call("cmux.settings.preview.end", params: [:], context: Self.gesture)
        await settle { harness.service.soundGate.volume == 0.8 }
        #expect(harness.service.soundGate.volume == 0.8, "leaving the preview restores the saved volume")
    }

    @Test func theReleasesWritePlaysAPreviewAtTheNewVolume() async throws {
        let harness = try await make(#"{"notifications": {"sound": "Glass", "sounds": {"volume": 0.8}}}"#)
        defer { harness.tearDown() }
        _ = try await harness.page.call("cmux.settings.preview", params: ["key": "notifications.sounds.volume", "value": 0.3],
                                        context: Self.gesture)
        _ = try await harness.page.call("cmux.settings.set", params: ["key": "notifications.sounds.volume", "value": 0.3],
                                        context: Self.gesture)
        _ = try await harness.page.call("cmux.settings.preview.end", params: [:], context: Self.gesture)
        #expect(harness.recorder.played.map(\.name) == ["Glass"], "the release previews the sound an agent finishing plays")
        #expect(harness.recorder.played.first?.volume == 0.3)
        await settle { harness.service.soundGate.volume == 0.3 }
        #expect(harness.service.preferences.sounds.volume == 0.3, "the written volume stays after the preview ends")

        // Another row's write plays nothing.
        _ = try await harness.page.call("cmux.settings.set", params: ["key": "notifications.sounds.cooldownSeconds", "value": 2],
                                        context: Self.gesture)
        #expect(harness.recorder.played.count == 1)
    }
}
