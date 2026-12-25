import Foundation
import Testing

/// Every window or panel that sets `sharingType = .none` (left out of screenshots, recordings and screen sharing)
/// is on this list with its security reason; any other is refused. Leo 2026-12-13: "i also want it to be
/// screenshot/screen-recordable. right now i cant even take a picture of it" (the read-folder ask, which held no
/// secret). A new entry needs a reason a screenshot must never hold.
@Suite struct CaptureSharingAllowlistTests {
    static let allowed: [String: String] = [
        "CmuxNextAgentPane/AgentPaneActAsMeCard.swift": "Computer use acting as me: consent an agent's capture must not hold",
        "CmuxNextBrowserHost/BrowserHost/AgentRenderWindows.swift": "invisible (alpha 0) agent render windows, never on screen for the person",
        "CmuxNextCookieImport/CookieImportConsentPanel.swift": "cookie import consent: an agent's capture must not hold Allow",
        "CmuxNextDesign/Dialog/CmuxDialogCaptureExcludedHost.swift": "the Passwords reveal sheet: a revealed password",
        "CmuxNextMacScreen/MacScreenApprovalPanel.swift": "a device asking to see or control this Mac: kept out of the very share it asks for",
        "CmuxNextServer/AddDevice/JoinConsentAskPanel.swift": "a machine asking to join: kept out of its own screen share",
    ]

    static var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    static func filesHidingFromCapture() throws -> Set<String> {
        let pattern = try NSRegularExpression(pattern: #"sharingType\s*=\s*\.none\b"#)
        var found = Set<String>()
        let root = sources.standardizedFileURL.path + "/"
        guard let walk = FileManager.default.enumerator(atPath: root) else { return found }
        for case let relative as String in walk where relative.hasSuffix(".swift") {
            let text = try String(contentsOfFile: root + relative, encoding: .utf8)
            for line in text.split(separator: "\n") {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                if pattern.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                    found.insert(relative)
                }
            }
        }
        return found
    }

    @Test func onlyAllowlistedWindowsHideFromScreenshots() throws {
        let found = try Self.filesHidingFromCapture()
        #expect(!found.isEmpty, "the scan reads \(Self.sources.path)")
        let unlisted = found.subtracting(Self.allowed.keys).sorted()
        #expect(unlisted.isEmpty, "sharingType = .none with no security reason on the allowlist: \(unlisted)")
        #expect(!found.contains("CmuxNextServer/AddDevice/ReadGrantAskPanel.swift"),
                "the read-folder ask is capturable (Leo 2026-12-13)")
    }
}
