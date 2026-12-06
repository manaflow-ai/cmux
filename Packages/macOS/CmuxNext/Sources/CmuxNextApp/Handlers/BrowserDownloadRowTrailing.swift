import CmuxNextBrowser
import CmuxNextDesign
import SwiftUI

/// Trailing action view for a download row in `BrowserDownloadsPopup`: shows
/// Discard / Keep Anyway buttons for dangerous or insecure downloads (CMUX-2530),
/// or the Show in Finder folder button on hover for finished safe downloads.
struct BrowserDownloadRowTrailing: View {
    let download: BrowserDownload
    let hovered: Bool
    let model: BrowserDownloadsPopupModel

    var body: some View {
        if download.canKeepOrDiscardWarning {
            HStack(spacing: 4) {
                Button(BrowserHitStrings.downloadDiscard) { download.discardWarning() }
                    .buttonStyle(.cmuxPressFill)
                    .font(Font(Typography.caption))
                    .foregroundStyle(model.colors.danger)
                Button(BrowserHitStrings.downloadKeepAnyway) { download.keepAnyway() }
                    .buttonStyle(.cmuxPressFill)
                    .font(Font(Typography.caption))
                    .foregroundStyle(model.colors.secondary)
            }
        } else {
            ZStack {
                if hovered, let file = BrowserDownloadsMenu.draggableFile(download) {
                    Button { model.onReveal(file) } label: {
                        Image(systemName: "folder")
                            .font(Font(Typography.body))
                            .foregroundStyle(model.colors.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.cmuxPressFill)
                    .themedHelp(BrowserHitStrings.downloadShowInFinder)
                    .accessibilityLabel(BrowserHitStrings.downloadShowInFinder)
                }
            }
            .frame(width: 24, height: 24)
        }
    }
}
