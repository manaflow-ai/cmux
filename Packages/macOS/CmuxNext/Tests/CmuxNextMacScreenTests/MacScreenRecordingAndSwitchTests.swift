import AppKit
@testable import CmuxNextMacScreen
import Foundation
import Testing

@MainActor
struct MacScreenRecordingAndSwitchTests {
    @Test func recordingFileURLMatchesFreshUTCFormatterAndSanitizesDeviceName() async {
        let fresh = DateFormatter()
        fresh.locale = Locale(identifier: "en_US_POSIX")
        fresh.timeZone = TimeZone(identifier: "UTC")
        fresh.dateFormat = "yyyy-MM-dd'T'HHmmss'Z'"

        let dates = [
            Date(timeIntervalSince1970: 0),
            Date(timeIntervalSince1970: 1_766_500_000),
            Date(timeIntervalSince1970: 1_798_000_123),
        ]
        for date in dates {
            let expectedStamp = fresh.string(from: date)
            let sanitized = MacScreenRecording.fileURL(device: "Leo/Mac:1\\Pro", at: date)
            #expect(sanitized.lastPathComponent == "Leo-Mac-1-Pro-\(expectedStamp).mp4")
            let blank = MacScreenRecording.fileURL(device: "   ", at: date)
            #expect(blank.lastPathComponent == "screen-\(expectedStamp).mp4")
        }

        // Exercise thread-local formatter cache concurrently off the main actor.
        let stamp = fresh.string(from: dates[1])
        let names = await Self.concurrentFileNames(date: dates[1])
        for name in names {
            #expect(name == "studio-\(stamp).mp4")
        }
    }

    private nonisolated static func concurrentFileNames(date: Date) async -> [String] {
        await withTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    MacScreenRecording.fileURL(device: "studio", at: date).lastPathComponent
                }
            }
            var out: [String] = []
            for await name in group { out.append(name) }
            return out
        }
    }

    @Test func switchKnobSetsShadowPathInOffAndOnStates() throws {
        _ = NSApplication.shared
        let toggle = MacScreenSwitch(id: "test.switch", label: "Test Switch")
        toggle.layoutSubtreeIfNeeded()
        let knob = try #require(toggle.layer?.sublayers?.first(where: { $0.shadowOpacity > 0 }))
        let offPath = try #require(knob.shadowPath)
        #expect(offPath.boundingBoxOfPath == knob.bounds)

        toggle.isOn = true
        toggle.layoutSubtreeIfNeeded()
        let onPath = try #require(knob.shadowPath)
        #expect(onPath.boundingBoxOfPath == knob.bounds)
    }
}
