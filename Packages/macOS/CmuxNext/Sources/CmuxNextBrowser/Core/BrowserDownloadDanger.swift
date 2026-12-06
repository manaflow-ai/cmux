public import Foundation

/// Security classification for a browser download (CMUX-2530), unifying
/// Chromium's `DownloadDangerType` / `InsecureDownloadStatus` (fork API 44),
/// Safe Browsing URL verdicts, and WebKit's insecure HTTP / mixed-content checks.
public nonisolated enum BrowserDownloadDanger: String, Hashable, Sendable {
    /// Executable, script, or archive file type that may harm the computer.
    case dangerousFile
    /// Source URL matched a Safe Browsing malware/phishing/host list.
    case maliciousURL
    /// File contents or download verdict classified as malicious.
    case maliciousContent
    /// File is not commonly downloaded or failed deep scanning.
    case uncommonContent
    /// Potentially unwanted software.
    case unwantedSoftware
    /// Downloaded over plain HTTP on a public host.
    case insecureConnection
    /// Plain HTTP download initiated from an HTTPS page (mixed content).
    case mixedContent

    /// True when the danger originates from Chromium `DownloadDangerType` or Safe Browsing.
    public var isDangerous: Bool {
        switch self {
        case .dangerousFile, .maliciousURL, .maliciousContent, .uncommonContent, .unwantedSoftware: true
        case .insecureConnection, .mixedContent: false
        }
    }

    /// True when the warning is due to insecure HTTP / mixed-content transport.
    public var isInsecure: Bool { !isDangerous }

    /// Maps Chromium's `download::DownloadDangerType` and
    /// `download::DownloadItem::InsecureDownloadStatus` integers (fork API 44).
    /// Returns nil when the download is safe or user-validated.
    public static func fromChromium(dangerType: Int32, insecureStatus: Int32) -> BrowserDownloadDanger? {
        switch dangerType {
        case 1: return .dangerousFile
        case 2, 7: return .maliciousURL
        case 3, 4, 14, 16, 19: return .maliciousContent
        case 5, 11, 12, 13, 17, 20, 21, 23: return .uncommonContent
        case 8: return .unwantedSoftware
        default: break // 0 NOT_DANGEROUS, 6 USER_VALIDATED, 9 ALLOWLISTED_BY_POLICY, 15 DEEP_SCANNED_SAFE
        }
        // InsecureDownloadStatus: 0 UNKNOWN, 1 SAFE, 2 VALIDATED, 3 WARN, 4 BLOCK, 5 SILENT_BLOCK
        if insecureStatus >= 3 { return .insecureConnection }
        return nil
    }

    public static func fromSafeBrowsing(_ threat: SafeBrowsingThreat) -> BrowserDownloadDanger {
        switch threat {
        case .malware, .socialEngineering: .maliciousURL
        case .unwantedSoftware, .potentiallyHarmfulApplication: .unwantedSoftware
        }
    }
}
