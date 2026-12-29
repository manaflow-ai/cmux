import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct WindowTitlebarFastPathTests {
    private final class RestingWindow: NSWindow, TrafficLightsResting {
        var restingTrafficLights: CGRect?
    }

    private final class FrameCountingView: NSView {
        var frameWriteCount = 0
        var hiddenWriteCount = 0

        override var frame: NSRect {
            get { super.frame }
            set {
                frameWriteCount += 1
                super.frame = newValue
            }
        }

        override var isHidden: Bool {
            get { super.isHidden }
            set {
                hiddenWriteCount += 1
                super.isHidden = newValue
            }
        }

        override var fittingSize: NSSize { NSSize(width: 44, height: 18) }
    }

    @Test func trafficLightsFrameReturnsRestingOrButtonUnion() {
        let window = RestingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        let resting = CGRect(x: 12, y: 392, width: 54, height: 14)
        window.restingTrafficLights = resting
        #expect(WindowTitlebar.trafficLightsFrame(in: window) == resting)

        window.restingTrafficLights = nil
        let frame = WindowTitlebar.trafficLightsFrame(in: window)
        #expect(frame != nil)
        #expect((frame?.width ?? 0) > 0)
        #expect((frame?.height ?? 0) > 0)
    }

    @Test func layoutAccessoriesSkipsRedundantWritesOnRepeatPass() {
        let badge = FrameCountingView()
        let indicator = FrameCountingView()
        let extensionStatus = FrameCountingView()
        let trailing = FrameCountingView()
        let band = CGRect(x: 72, y: 10, width: 100, height: 24)

        WindowTitlebar.layoutAccessories(
            after: band,
            badge: badge,
            indicator: indicator,
            indicatorWidth: 28,
            centeredOn: 22,
            scale: 2,
            extensionStatus: extensionStatus,
            extensionStatusWidth: 36,
            trailing: trailing,
            showsTrailing: true
        )
        let firstFrames = (badge.frameWriteCount, indicator.frameWriteCount, extensionStatus.frameWriteCount, trailing.frameWriteCount)
        let firstHidden = trailing.hiddenWriteCount
        #expect(firstFrames == (1, 1, 1, 1))
        #expect(firstHidden == 0)

        WindowTitlebar.layoutAccessories(
            after: band,
            badge: badge,
            indicator: indicator,
            indicatorWidth: 28,
            centeredOn: 22,
            scale: 2,
            extensionStatus: extensionStatus,
            extensionStatusWidth: 36,
            trailing: trailing,
            showsTrailing: true
        )
        #expect((badge.frameWriteCount, indicator.frameWriteCount, extensionStatus.frameWriteCount, trailing.frameWriteCount) == firstFrames)
        #expect(trailing.hiddenWriteCount == firstHidden)

        WindowTitlebar.layoutAccessories(
            after: band,
            badge: badge,
            indicator: indicator,
            indicatorWidth: 28,
            centeredOn: 22,
            scale: 2,
            extensionStatus: extensionStatus,
            extensionStatusWidth: 36,
            trailing: trailing,
            showsTrailing: false
        )
        #expect(trailing.isHidden)
        #expect(trailing.hiddenWriteCount == 1)
    }
}
