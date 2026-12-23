#if os(iOS)
public import SwiftUI

public enum RecentPhotoChipMetrics {
    public static let thumbnail: CGFloat = 36
    /// The chip's height, both of its targets included.
    public static let height: CGFloat = 48
    /// Between the chip and the composer under it.
    public static let gap: CGFloat = 8
}

/// "Send photo?" over a composer: the photo just taken, small, and a close button. A tap on it attaches
/// the photo to the draft; nothing is sent until the person sends the message.
public struct RecentPhotoChip: View {
    let suggestion: RecentPhotoMonitor.Suggestion
    let title: String
    let dismissLabel: String
    let attach: () -> Void
    let dismiss: () -> Void

    /// The words come from the composer's own string catalog.
    public init(suggestion: RecentPhotoMonitor.Suggestion, title: String, dismissLabel: String,
                attach: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.suggestion = suggestion
        self.title = title
        self.dismissLabel = dismissLabel
        self.attach = attach
        self.dismiss = dismiss
    }

    public var body: some View {
        HStack(spacing: 0) {
            Button(action: attach) {
                HStack(spacing: 10) {
                    Image(decorative: suggestion.thumbnail.image, scale: 3)
                        .resizable()
                        .scaledToFill()
                        .frame(width: RecentPhotoChipMetrics.thumbnail, height: RecentPhotoChipMetrics.thumbnail)
                        .clipShape(.rect(cornerRadius: 10, style: .continuous))
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.leading, 6)
                .frame(height: RecentPhotoChipMetrics.height)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("composer.recentPhoto.attach")
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: RecentPhotoChipMetrics.height)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dismissLabel)
            .accessibilityIdentifier("composer.recentPhoto.dismiss")
        }
        // The chip keeps one height, so its words stop growing where they would leave it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .mobileGlassField(cornerRadius: 16)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.recentPhoto")
    }
}
#endif
