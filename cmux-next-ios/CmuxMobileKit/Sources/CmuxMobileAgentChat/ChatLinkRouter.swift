#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileModel
import Foundation
import UIKit

/// Routes a link tapped in an agent chat transcript (tap, long-press "Open Link",
/// VoiceOver action, or SwiftUI `@Environment(\.openURL)`):
/// - `cmux://` and cmux universal links open in-app via `CmuxLinkOpener`.
/// - File links (`FileLink`: paths, `file://`, `path:line`) open the in-app file preview.
/// - Web and system links (`http`, `https`, `mailto`, `tel`, `sms`, `facetime`) open via
///   `UIApplication.shared.open`, so universal links open their app (e.g. GitHub) and
///   everything else opens in the person's default browser (Chrome if set).
/// - Anything else (in-page `#fragment`, `javascript:`, unknown schemes) is ignored.
@MainActor
enum ChatLinkRouter {
    enum Outcome: Equatable {
        case cmux
        case file(reference: String, line: Int?)
        case external
        case ignored
    }

    static let externalSchemes: Set<String> = ["http", "https", "mailto", "tel", "sms", "facetime"]

    /// Default external opener (`UIApplication.shared.open`); overridable in tests so end-to-end
    /// native-cell link tests can assert the URL handed to UIKit without leaving the test host.
    static var externalOpener: (URL) -> Void = { UIApplication.shared.open($0) }

    /// Routes `url` to its destination and returns what handled it.
    /// Injectable handlers let tests verify every branch without leaving the test host.
    @discardableResult
    static func open(
        _ url: URL,
        openCmux: (URL) -> Bool = { CmuxLinkOpener.shared.open($0) },
        openFile: ((String, Int?) -> Void)? = nil,
        openExternal: ((URL) -> Void)? = nil
    ) -> Outcome {
        if openCmux(url) { return .cmux }
        if let link = FileLink(url: url), let openFile {
            openFile(link.reference, link.line)
            return .file(reference: link.reference, line: link.line)
        }
        if let scheme = url.scheme?.lowercased(), externalSchemes.contains(scheme) {
            (openExternal ?? externalOpener)(url)
            return .external
        }
        return .ignored
    }
}
#endif
