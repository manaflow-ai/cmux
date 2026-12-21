import AppKit
import CmuxUpdater
import Foundation
@preconcurrency import Sparkle
import SwiftUI
import Testing
@testable import CmuxUpdaterUI

/// The classic update prompt shows the cmux NEXT notice only on a classic-to-NEXT offer, and grows to fit it.
/// Set CMUX_UPDATE_GALLERY_DIR to also write each rendering as a PNG (light and dark).
@MainActor
@Suite(.serialized)
struct NextEditionNoticeViewTests {
    private final class Host: UpdateActionsHost {
        func checkForUpdatesInCustomUI() {}
        func attemptUpdate() {}
        func copyUpdateDetails(_ text: String) -> Bool { true }
        var updateLogPath: String { "/dev/null" }
    }

    private func item(_ version: String) throws -> SUAppcastItem {
        let enclosure: [String: Any] = ["url": "https://example.com/cmux.zip", "length": "48000000",
                                        "sparkle:version": version, "sparkle:shortVersionString": version]
        return try #require(SUAppcastItem(dictionary: ["title": "cmux \(version)", "pubDate": "Wed, 17 Dec 2026 12:00:00 +0000",
                                                       "enclosure": enclosure]))
    }

    private func render(offered: String, running: String, dark: Bool, name: String) throws -> NSSize {
        let model = UpdateStateModel()
        model.applyDriverState(.updateAvailable(.init(appcastItem: try item(offered), reply: { _ in })))
        let view = NSHostingView(rootView: UpdatePopoverView(model: model, actions: Host())
            .environment(\.updateRunningVersion, running)
            .background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = view.fittingSize
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        if let dir = ProcessInfo.processInfo.environment["CMUX_UPDATE_GALLERY_DIR"],
           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
        return size
    }

    @Test(arguments: [false, true])
    func classicOfferedNextGrowsToShowTheNotice(dark: Bool) throws {
        let next = try render(offered: "2.0.0", running: "0.65.2.2", dark: dark, name: "classic-to-next")
        let classic = try render(offered: "0.65.3", running: "0.65.2.2", dark: dark, name: "classic-to-classic")
        #expect(next.width == classic.width)
        #expect(next.height > classic.height + 20, "the notice adds its wrapped lines: \(next) vs \(classic)")
    }
}
