import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor
@Suite struct RemoteLatencyBannerFastPathTests {
    @Test func bannerCachesDetailPaintAndLayoutAcrossTelemetryTicks() {
        _ = NSApplication.shared
        let banner = RemoteLatencyBanner(frame: NSRect(x: 0, y: 0, width: 320, height: 48))
        banner.appearance = NSAppearance(named: .aqua)
        banner.layout()
        let firstSurfaceFrame = banner.subviews.first?.frame
        #expect(firstSurfaceFrame == banner.bounds)

        var state = RemotePaneState(hostName: "mac-studio", interactiveMaxRttMs: 80)
        state.status = RemoteViewStatus(path: .direct, rttMs: 145, state: .streaming)
        var colors = RemotePaneColors()
        colors.textPrimary = .black
        colors.textSecondary = .darkGray
        colors.attention = .systemOrange
        colors.selectionFill = .systemBlue
        colors.hoverFill = .lightGray

        banner.update(state: state, colors: colors)
        let firstDetail = banner.appliedDetailKey
        let firstPaint = banner.appliedPaintKey
        #expect(firstDetail?.rtt == 145)
        #expect(firstDetail?.path == .direct)
        #expect(firstDetail?.limit == 80)
        #expect(firstPaint != nil)

        // Steady-state tick + layout preserves detail, paint, and surface geometry.
        banner.update(state: state, colors: colors)
        banner.layout()
        #expect(banner.appliedDetailKey == firstDetail)
        #expect(banner.appliedPaintKey == firstPaint)
        #expect(banner.subviews.first?.frame == firstSurfaceFrame)

        // Latency change updates detail cache only; color change updates paint cache.
        state.status = RemoteViewStatus(path: .direct, rttMs: 210, state: .streaming)
        banner.update(state: state, colors: colors)
        #expect(banner.appliedDetailKey?.rtt == 210)
        #expect(banner.appliedPaintKey == firstPaint)

        colors.textPrimary = .white
        banner.update(state: state, colors: colors)
        #expect(banner.appliedPaintKey != firstPaint)
    }
}
