@testable import CmuxNextFilePages
@testable import CmuxNextApp
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFilesUI
import CmuxNextPages
import CmuxNextPalette
import CmuxNextSettings
@testable import CmuxNextTerminal
import CryptoKit
import Foundation
import Testing

@MainActor @Suite
struct AppRuntimeHotPathBenchTests {
    // MARK: - Release (-O) Microbenchmarks

    @Test func releaseHotPathMicrobenchmarks() throws {
        let env = ProcessInfo.processInfo.environment
        let scale = max(1, Int(env["CMUX_BENCH_SCALE"] ?? "") ?? 10)
        let rounds = max(1, Int(env["CMUX_BENCH_ROUNDS"] ?? "") ?? 5)

        let clock = ContinuousClock()
        func toNs(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9
        }
        func median(_ xs: [Double]) -> Double {
            let s = xs.sorted()
            return s[s.count / 2]
        }
        func measure(_ label: String, iterations: Int, before: () -> Int, after: () -> Int) {
            var warm = 0
            for _ in 0..<max(1, iterations / 10) {
                warm &+= before()
                warm &+= after()
            }
            var beforePerOp: [Double] = []
            var afterPerOp: [Double] = []
            beforePerOp.reserveCapacity(rounds)
            afterPerOp.reserveCapacity(rounds)
            for round in 0..<rounds {
                var sinkBefore = warm
                var sinkAfter = warm
                let dBefore: Duration
                let dAfter: Duration
                if round % 2 == 0 {
                    let t0 = clock.now
                    for _ in 0..<iterations { sinkBefore &+= before() }
                    dBefore = t0.duration(to: clock.now)
                    let t1 = clock.now
                    for _ in 0..<iterations { sinkAfter &+= after() }
                    dAfter = t1.duration(to: clock.now)
                } else {
                    let t1 = clock.now
                    for _ in 0..<iterations { sinkAfter &+= after() }
                    dAfter = t1.duration(to: clock.now)
                    let t0 = clock.now
                    for _ in 0..<iterations { sinkBefore &+= before() }
                    dBefore = t0.duration(to: clock.now)
                }
                #expect(sinkBefore == sinkAfter, "Benchmark parity mismatch for \(label)")
                beforePerOp.append(toNs(dBefore) / Double(iterations))
                afterPerOp.append(toNs(dAfter) / Double(iterations))
            }
            let perBefore = median(beforePerOp)
            let perAfter = median(afterPerOp)
            let speedup = perAfter > 0 ? perBefore / perAfter : 0
            print(String(format: "BENCH | %-44s | %10.1f ns | %10.1f ns | %6.1fx", (label as NSString).utf8String ?? "", perBefore, perAfter, speedup))
        }

        // 1. IconPickerPrefsStore.wire / page / merge
        let prefsRecents: [CmuxNextSettings.JSONValue] = (0..<36).map { i in
            let entry: [String: CmuxNextSettings.JSONValue] = [
                "key": .string("sf:icon.\(i)"),
                "count": .number(Double(i + 1)),
                "last": .number(Double(1_700_000_000 + i)),
            ]
            return .object(entry)
        }
        let prefsPage: CmuxNextSettings.JSONValue = .object([
            "tone": .number(2),
            "symbolMode": .string("monochrome"),
            "recents": .array(prefsRecents),
        ])
        let prefsWire = try #require(IconPickerPrefsStore.wire(prefsPage))
        let largeTheirsRecents: [CmuxNextSettings.JSONValue] = (0..<120).map { i in
            let entry: [String: CmuxNextSettings.JSONValue] = [
                "key": .string("k\(i)"),
                "count": .number(Double(i)),
                "last": .number(Double(1_700_000_000 + i * 7)),
            ]
            return .object(entry)
        }
        let largeTheirs: CmuxNextSettings.JSONValue = .object([
            "tone": .number(1),
            "recents": .array(largeTheirsRecents),
        ])
        let largeOursRecents: [CmuxNextSettings.JSONValue] = (60..<180).map { i in
            let entry: [String: CmuxNextSettings.JSONValue] = [
                "key": .string("k\(i)"),
                "count": .number(Double(i + 2)),
                "last": .number(Double(1_700_000_000 + i * 5)),
            ]
            return .object(entry)
        }
        let largeOurs: CmuxNextSettings.JSONValue = .object([
            "tone": .number(3),
            "recents": .array(largeOursRecents),
        ])
        measure("IconPickerPrefsStore.wire (36 recents)", iterations: 40 * scale,
                before: { AppRuntimeHotPathParityTests.refIconPickerWire(prefsPage) != nil ? 1 : 0 },
                after: { IconPickerPrefsStore.wire(prefsPage) != nil ? 1 : 0 })
        measure("IconPickerPrefsStore.page (36 recents)", iterations: 40 * scale,
                before: { AppRuntimeHotPathParityTests.refIconPickerPage(prefsWire) != nil ? 1 : 0 },
                after: { IconPickerPrefsStore.page(prefsWire) != nil ? 1 : 0 })
        measure("IconPickerPrefs.merge (120+120 recents)", iterations: 40 * scale,
                before: { AppRuntimeHotPathParityTests.refIconPickerMerge(largeTheirs, largeOurs)["recents"]?.arrayValue?.count ?? 0 },
                after: { IconPickerPrefs.merge(largeTheirs, largeOurs)["recents"]?.arrayValue?.count ?? 0 })

        // 2. ControlSessions.shortHost
        let host = "dev-backend.us-central1-b.c.example.internal"
        measure("ControlSessions.shortHost (FQDN)", iterations: 500 * scale,
                before: { AppRuntimeHotPathParityTests.refShortHost(host).utf8.count },
                after: { ControlSessions.shortHost(host).utf8.count })

        // 3. TabSearchEntries.entries (4 windows, 32 workspaces, 256 open tabs)
        let topology = AppRuntimeHotPathParityTests.sampleTopology(windows: 4, workspacesPerWindow: 8, panesPerWorkspace: 2, tabsPerPane: 4)
        let facts = AppRuntimeHotPathParityTests.sampleFacts(topology: topology)
        measure("TabSearchEntries.entries (256 tabs)", iterations: 15 * scale,
                before: { AppRuntimeHotPathParityTests.refTabSearchEntries(topology, facts).count },
                after: { TabSearchEntries.entries(topology, facts).count })

        // 4. BookmarkChromiumSync.cmuxID
        let uuid = "A1B2C3D4-E5F6-7890-ABCD-EF1234567890"
        measure("BookmarkChromiumSync.cmuxID", iterations: 500 * scale,
                before: { AppRuntimeHotPathParityTests.refCmuxID(uuid).utf8.count },
                after: { BookmarkChromiumSync.cmuxID(uuid).utf8.count })

        // 5. BrowserTabOpen.machineKey
        let machine = "vm-prod-east-00192837"
        measure("BrowserTabOpen.machineKey (SHA-256+hex)", iterations: 200 * scale,
                before: { AppRuntimeHotPathParityTests.refMachineKey(machine).utf8.count },
                after: { BrowserTabOpen.machineKey(machine: machine).utf8.count })

        // 6. FeedInstallPrincipal.install(ofToken:)
        let payloadB64 = Data(#"{"sub":"usr_01928374","env":"prod","inst":"inst_0192837465abcdef","iat":1700000000,"exp":1700003600}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let jwt = "eyJhbGciOiJFZERTQSIsInR5cCI6IkpXVCJ9.\(payloadB64).c2lnbmF0dXJlLWJ5dGVz"
        measure("FeedInstallPrincipal.install(ofToken:)", iterations: 100 * scale,
                before: { AppRuntimeHotPathParityTests.refInstallOfToken(jwt)?.utf8.count ?? 0 },
                after: { FeedInstallPrincipal.install(ofToken: jwt)?.utf8.count ?? 0 })

        // 7. GhosttyThemeFiles.merge (24 base lines + 16 edits)
        let baseTheme = (0..<16).map { "palette = \($0)=#112233" } + [
            "background = #1e1e2e", "foreground = #cdd6f4", "cursor-color = #f5e0dc",
            "selection-background = #585b70", "selection-foreground = #cdd6f4",
        ]
        let themeEdits = (0..<12).map { "palette = \($0)=#445566" } + ["background = #000000", "foreground = #ffffff", "# cmux-accent = #ff00aa"]
        measure("GhosttyThemeFiles.merge (21 base, 15 edits)", iterations: 50 * scale,
                before: { AppRuntimeHotPathParityTests.refGhosttyMerge(baseTheme, themeEdits).count },
                after: { GhosttyThemeFiles.merge(baseTheme, themeEdits).count })

        // 8. TerminalDefaultColors.init(_:)
        let ghosttyColors = GhosttyThemeColors(
            background: .init(r: 0x1e, g: 0x1e, b: 0x2e),
            foreground: .init(r: 0xcd, g: 0xd6, b: 0xf4),
            palette: [],
            selectionBackground: nil,
            selectionForeground: nil,
            cursor: .init(r: 0xf5, g: 0xe0, b: 0xdc),
            backgroundOpacity: 1,
            backgroundBlur: 0
        )
        measure("TerminalDefaultColors.init (3 hex colors)", iterations: 500 * scale,
                before: { AppRuntimeHotPathParityTests.refTerminalDefaultColors(ghosttyColors).foreground.utf8.count },
                after: { TerminalDefaultColors(ghosttyColors).foreground.utf8.count })

        // 9. CrashReportWriter.iso / stamp / safe
        let now = Date(timeIntervalSince1970: 1_767_225_600.456)
        measure("CrashReportWriter.iso", iterations: 200 * scale,
                before: { AppRuntimeHotPathParityTests.refCrashISO(now).utf8.count },
                after: { CrashReportWriter.iso(now).utf8.count })
        measure("CrashReportWriter.stamp", iterations: 200 * scale,
                before: { AppRuntimeHotPathParityTests.refCrashStamp(now).utf8.count },
                after: { CrashReportWriter.stamp(now).utf8.count })
        let unsafeText = "com.cmuxterm.app.next/renderer:crash (main)"
        measure("CrashReportWriter.safe", iterations: 500 * scale,
                before: { AppRuntimeHotPathParityTests.refCrashSafe(unsafeText).utf8.count },
                after: { CrashReportWriter.safe(unsafeText).utf8.count })

        // 10. AgentReplySites.resolveSites (30 reply URLs x 100 open tabs)
        let replyURLs: [URL] = (0..<30).compactMap { URL(string: "https://site\($0 % 15).example.com/docs/page/\($0)?v=1") }
        let tabSnaps: [AgentReplySites.TabSnapshot] = (0..<100).compactMap { i in
            guard let url = URL(string: "https://site\(i % 25).example.com/docs/page/\(i % 35)?v=1"),
                  let icon = URL(string: "https://site\(i % 25).example.com/favicon.ico") else { return nil }
            return AgentReplySites.TabSnapshot(url: url, icon: icon, title: "Title \(i)", key: "tab_\(i)")
        }
        let dummyPNG = Data([0x89, 0x50, 0x4E, 0x47])
        measure("AgentReplySites.resolveSites (30x100)", iterations: 15 * scale,
                before: { AppRuntimeHotPathParityTests.refResolveSites(for: replyURLs, tabs: tabSnaps) { _, _ in dummyPNG }.count },
                after: { AgentReplySites.resolveSites(for: replyURLs, tabs: tabSnaps) { _, _ in dummyPNG }.count })

        // 11. FileExplorerModel.buildGitIndex (300 dirty files)
        let gitEntries: [String: FileGitState] = Dictionary(uniqueKeysWithValues: (0..<300).map { i in
            ("Packages/Module\(i % 10)/Sources/Group\(i % 15)/File\(i).swift", FileGitState.modified)
        })
        measure("FileExplorerModel.buildGitIndex (300 files)", iterations: 20 * scale,
                before: { AppRuntimeHotPathParityTests.refBuildGitIndex(topPath: "/Users/dev/workspace/cmux", parsed: gitEntries).folders.count },
                after: { FileExplorerModel.buildGitIndex(topPath: "/Users/dev/workspace/cmux", parsed: gitEntries).folders.count })

        // 12. FirstPartyPageSchemes.entries (33 pages)
        let fpTmp = FileManager.default.temporaryDirectory.appendingPathComponent("fp-bench-\(UUID().uuidString)")
        let fpRes = fpTmp.appendingPathComponent("Resources")
        let fpWeb = fpRes.appendingPathComponent("webviews-app")
        try FileManager.default.createDirectory(at: fpWeb, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fpTmp) }
        var fpRoots: [String: URL] = [:]
        for descriptor in FirstPartyPageSchemes.descriptors {
            fpRoots[descriptor.id] = fpWeb
        }
        measure("FirstPartyPageSchemes.entries (33 pages)", iterations: 10 * scale,
                before: { AppRuntimeHotPathParityTests.refFirstPartyEntries(roots: fpRoots, bundleResources: fpRes).count },
                after: { FirstPartyPageSchemes.entries(roots: fpRoots, bundleResources: fpRes).count })

        // 13. IconAssetKind.image.mediaType(of:)
        let webp = Data([0x52, 0x49, 0x46, 0x46, 0x20, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x20])
        measure("IconAssetKind.mediaType (WebP magic)", iterations: 1_000 * scale,
                before: { AppRuntimeHotPathParityTests.refImageMediaType(webp)?.utf8.count ?? 0 },
                after: { IconAssetKind.image.mediaType(of: webp)?.utf8.count ?? 0 })
    }

}
