#if DEBUG && canImport(UIKit)
import AVFoundation
import UIKit

/// DEBUG: a line over a playing video with how it plays (`-cmux-mobile-video-hud`, the streaming
/// runs): `stream` or `whole`, the time from the tap to its first frame, the bytes held of the
/// file, and the player's state. Its accessibility value carries the same for a UI test.
public final class StreamingVideoHUD: UILabel {
    public static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-cmux-mobile-video-hud") }

    private weak var player: AVPlayer?
    private var url: URL?
    private var timer: Timer?

    public init() {
        super.init(frame: .zero)
        font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        textColor = .white
        backgroundColor = UIColor.black.withAlphaComponent(0.6)
        numberOfLines = 0
        layer.cornerRadius = 6
        layer.masksToBounds = true
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityIdentifier = "video.hud"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows `player`'s state, read four times a second while the label is in a window.
    public func attach(_ player: AVPlayer, url: URL) {
        self.player = player
        self.url = url
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { timer?.invalidate(); timer = nil }
    }

    private static func localBytes(_ url: URL) -> Int64 {
        guard url.isFileURL else { return -1 }
        return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    private func refresh() {
        guard let player, let url else { return }
        let mode = StreamingVideo.isStream(url) ? "stream" : "whole"
        let first = StartTiming.firstFrameMs[ObjectIdentifier(player)].map { "\($0) ms" } ?? "…"
        let seek = StartTiming.seekMs[ObjectIdentifier(player)].map { " · seek \($0) ms" } ?? ""
        let state = switch player.timeControlStatus {
        case .playing: "playing"
        case .paused: "paused"
        case .waitingToPlayAtSpecifiedRate: "buffering"
        @unknown default: "?"
        }
        let buffered = StreamingVideoBuffer.fractions(of: player.currentItem).last.map { String(format: "%.0f%%", $0.upperBound * 100) } ?? "0%"
        let failed = player.currentItem?.status == .failed ? " failed" : ""
        Task { @MainActor [weak self] in
            let stats = await StreamingVideo.stats(for: url)
            let fileBytes = stats?.byteCount ?? Self.localBytes(url)
            let held = stats.map {
                String(format: "%.1f/%.1f MB", Double($0.heldBytes) / 1e6, Double($0.byteCount) / 1e6)
            } ?? String(format: "local file %.1f MB", Double(fileBytes) / 1e6)
            guard let self else { return }
            let line = "\(mode) · first frame \(first)\(seek) · \(held) · loaded to \(buffered) · \(state)\(failed)"
            self.text = " " + line + " "
            self.accessibilityValue = "mode=\(mode) first_frame_ms=\(StartTiming.firstFrameMs[ObjectIdentifier(player)] ?? -1) seek_ms=\(StartTiming.seekMs[ObjectIdentifier(player)] ?? -1) state=\(state) time=\(String(format: "%.2f", player.currentTime().seconds)) bytes=\(fileBytes)\(failed) trace=\((stats?.trace ?? []).joined(separator: ","))"
            self.sizeToFit()
            self.invalidateIntrinsicContentSize()
            self.superview?.setNeedsLayout()
        }
    }
}
#endif
