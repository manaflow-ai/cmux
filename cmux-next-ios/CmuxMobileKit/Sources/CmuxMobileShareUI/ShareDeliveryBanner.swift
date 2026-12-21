#if canImport(UIKit)
import CmuxMobileShare
import CmuxSpinner
import SwiftUI

/// A share the app is sending (ShareDeliveries in CmuxMobileShell): its job and where it is.
public struct ShareDelivery: Identifiable, Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Behind another share.
        case queued
        /// The destination's Mac is offline: it goes when the Mac is back.
        case waiting(mac: String)
        /// A video made ready for Chief (its 720p copy), 0...1.
        case preparing(Double)
        /// Bytes on the Mac of the share's files.
        case uploading(sent: Int64, total: Int64)
        /// The message itself.
        case sending
        case sent
        case failed(String)
    }

    public var job: ShareJob
    public var phase: Phase
    public var id: UUID { job.id }

    public init(job: ShareJob, phase: Phase = .queued) {
        self.job = job
        self.phase = phase
    }

    public var isFinished: Bool {
        switch phase {
        case .sent, .failed: true
        default: false
        }
    }

    /// 0...1 for the bar; nil when there is nothing to measure.
    public var fraction: Double? {
        switch phase {
        case .preparing(let value): value
        case .uploading(let sent, let total): total > 0 ? min(1, Double(sent) / Double(total)) : nil
        case .sending: 1
        default: nil
        }
    }
}

/// Over every screen while a share is on its way: where it goes, how far it is, and Retry or Open.
public struct ShareDeliveryBanner: View {
    let delivery: ShareDelivery
    let more: Int
    let retry: () -> Void
    let dismiss: () -> Void
    let open: () -> Void

    public init(delivery: ShareDelivery, more: Int, retry: @escaping () -> Void, dismiss: @escaping () -> Void,
                open: @escaping () -> Void) {
        self.delivery = delivery
        self.more = more
        self.retry = retry
        self.dismiss = dismiss
        self.open = open
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ShareDestinationIcon(destination: delivery.job.destination)
                    .scaleEffect(0.9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                trailing
            }
            if let fraction = delivery.fraction, !delivery.isFinished {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .accessibilityIdentifier("share.delivery.progress")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture { if case .sent = delivery.phase { open() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("share.delivery")
    }

    private var isFailed: Bool { if case .failed = delivery.phase { return true } else { return false } }

    @ViewBuilder private var trailing: some View {
        switch delivery.phase {
        case .failed:
            Button(ShareStrings.retry, action: retry)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("share.delivery.retry")
            closeButton
        case .sent:
            Button(ShareStrings.open, action: open)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("share.delivery.open")
            closeButton
        case .waiting:
            Image(systemName: "moon.zzz.fill").foregroundStyle(.secondary)
            closeButton
        default:
            CmuxSpinner(.inline)
        }
    }

    private var closeButton: some View {
        Button(action: dismiss) {
            Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26).background(Color(.tertiarySystemFill), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ShareStrings.dismiss)
        .accessibilityIdentifier("share.delivery.dismiss")
    }

    private var title: String {
        let name = delivery.job.destination.title
        switch delivery.phase {
        case .sent: return ShareStrings.sentTo(name)
        case .failed: return ShareStrings.notSentTo(name)
        default: return ShareStrings.sendingTo(name)
        }
    }

    private var detail: String {
        var line: String
        switch delivery.phase {
        case .queued: line = ShareStrings.queued
        case .waiting(let mac): line = ShareStrings.waitingFor(mac)
        case .preparing: line = ShareStrings.preparingVideo
        case .uploading(let sent, let total):
            line = ShareStrings.uploaded(ByteCountFormatter.string(fromByteCount: sent, countStyle: .file),
                                         ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
        case .sending: line = ShareStrings.delivering
        case .sent: line = ShareDeliveryBanner.summary(delivery.job)
        case .failed(let message): line = message
        }
        if more > 0 { line += " · " + ShareStrings.more(more) }
        return line
    }

    /// "2 photos and a message", for the sent line.
    static func summary(_ job: ShareJob) -> String {
        let photos = job.items.filter { $0.kind == .image }.count
        let videos = job.items.filter { $0.kind == .video }.count
        let files = job.items.filter { $0.kind == .file }.count
        var parts: [String] = []
        if photos > 0 { parts.append(ShareStrings.photos(photos)) }
        if videos > 0 { parts.append(ShareStrings.videos(videos)) }
        if files > 0 { parts.append(ShareStrings.files(files)) }
        if !job.text.isEmpty { parts.append(ShareStrings.aMessage) }
        return ListFormatter.localizedString(byJoining: parts)
    }
}
#endif
