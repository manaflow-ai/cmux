#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CmuxConversationGeometry

@Suite struct ConversationPhotoFlightTests {
    @Test func springRunsFromZeroToOneMonotonically() {
        for omega in [ConversationPhotoFlight.openOmega, ConversationPhotoFlight.closeOmega] {
            #expect(ConversationPhotoFlight.progress(at: 0, omega: omega) == 0)
            #expect(ConversationPhotoFlight.progress(at: ConversationPhotoFlight.settleTime(omega: omega), omega: omega) == 1)
            var last: CGFloat = 0
            for frame in 1...40 {
                let p = ConversationPhotoFlight.progress(at: Double(frame) / 60, omega: omega)
                #expect(p >= last)
                #expect(p <= 1)
                last = p
            }
        }
    }

    /// iOS 26.5 simulator Messages (Quick Look), 60 fps: the photo's left
    /// edge as it flies between a 250 pt bubble and the full-width photo,
    /// measured from the frame the bubble hides.
    @Test func flightMatchesMessagesOpenAndClose() {
        let open = ConversationPhotoFlight.openOmega
        #expect(abs(ConversationPhotoFlight.progress(at: 0.075, omega: open) - 0.597) < 0.03)
        #expect(abs(ConversationPhotoFlight.progress(at: 0.144, omega: open) - 0.896) < 0.03)
        let close = ConversationPhotoFlight.closeOmega
        #expect(abs(ConversationPhotoFlight.progress(at: 0.093, omega: close) - 0.537) < 0.03)
        #expect(abs(ConversationPhotoFlight.progress(at: 0.177, omega: close) - 0.85) < 0.03)
        // The open lands in about a third of a second, the close in under half.
        #expect(ConversationPhotoFlight.settleTime(omega: open) < 0.36)
        #expect(ConversationPhotoFlight.settleTime(omega: close) < 0.5)
    }

    /// Messages' drag to dismiss (iOS 26.5): the photo shrinks linearly with
    /// the downward drag (0.93 at 92 pt, 0.865 at 176, 0.82 at 240) while a
    /// black veil over the transcript fades (0.77, 0.56, 0.40 opaque).
    @Test func dragShrinksPhotoAndFadesTheBlackVeilAsMessagesDoes() {
        #expect(abs(ConversationPhotoFlight.dragScale(translation: 92) - 0.93) < 0.01)
        #expect(abs(ConversationPhotoFlight.dragScale(translation: 176) - 0.865) < 0.01)
        #expect(abs(ConversationPhotoFlight.dragScale(translation: 240) - 0.82) < 0.01)
        // The veil, from the iPhone recording's two drags: the transcript's
        // white text at 18% (88 to 93 pt), 36% (174 to 189 pt), 52% (248 pt).
        #expect(abs(ConversationPhotoFlight.dragPresentation(translation: 90) - 0.82) < 0.02)
        #expect(abs(ConversationPhotoFlight.dragPresentation(translation: 181) - 0.64) < 0.02)
        #expect(abs(ConversationPhotoFlight.dragPresentation(translation: 248) - 0.48) < 0.03)
        // Dragging up neither grows the photo nor darkens past opaque.
        #expect(ConversationPhotoFlight.dragScale(translation: -50) == 1)
        #expect(ConversationPhotoFlight.dragPresentation(translation: -50) == 1)
        #expect(ConversationPhotoFlight.dragPresentation(translation: 900) == 0)
    }

    /// iOS 26 Messages opens a photo full screen on black with its chrome
    /// hidden (a tap shows it on the system background); iOS 27 opens with a
    /// close button and Share only, 16 pt in, 4 pt under the safe area.
    /// iOS 26's bottom row is Reply and Share, the same size and the same
    /// distance in from each side, with no Tapback button beside Reply
    /// (Aziz, 2026-12-14: "the bottom left quoted + button is unnecessary").
    @Test func viewerChromePerOS() {
        #expect(ConversationPhotoViewerLayout.opensWithChromeHidden(.quickLook26))
        #expect(!ConversationPhotoViewerLayout.opensWithChromeHidden(.topBar27))
        #expect(ConversationPhotoViewerLayout.closeFrame(.topBar27, width: 440, safeTop: 62) == CGRect(x: 16, y: 66, width: 44, height: 44))
        #expect(ConversationPhotoViewerLayout.shareFrame(.topBar27, width: 440, safeTop: 62, bottom: 956) == CGRect(x: 380, y: 66, width: 44, height: 44))
        #expect(!ConversationPhotoViewerLayout.showsTitle(.topBar27))
        #expect(!ConversationPhotoViewerLayout.showsReply(.topBar27))
        #expect(ConversationPhotoViewerLayout.showsTitle(.quickLook26))
        #expect(ConversationPhotoViewerLayout.showsReply(.quickLook26))
        let reply = ConversationPhotoViewerLayout.replyFrame(bottom: 874)
        let share = ConversationPhotoViewerLayout.shareFrame(.quickLook26, width: 402, safeTop: 62, bottom: 874)
        #expect(reply == CGRect(x: 28, y: 798, width: 48, height: 48))
        #expect(reply.size == share.size && reply.minY == share.minY)
        #expect(reply.minX == 402 - share.maxX)
        #expect(ConversationPhotoViewerLayout.closeFrame(.quickLook26, width: 402, safeTop: 62) == CGRect(x: 342, y: 62, width: 44, height: 44))
    }

    @Test func outlineIsSquareFullScreenAndTheBubbleAtFullRadius() {
        let rect = CGRect(x: 0, y: 0, width: 260, height: 200)
        // Full screen: a plain rectangle, so no corner ever shows rounded there.
        #expect(ConversationPhotoFlight.outline(in: rect, radius: 0, side: .trailing, tailed: true).boundingBox == rect)
        // At the bubble: the tail drops into the reserved strip below the body.
        let radius: CGFloat = 20.1435546875
        let bubble = ConversationPhotoFlight.outline(in: rect, radius: radius, side: .trailing, tailed: true)
        let body = CGRect(x: 0, y: 0, width: 260, height: 200 - ConversationBubbleGeometry.iOSTailDrop(radius: radius))
        let expected = ConversationBubbleGeometry.iOSPath(in: body, side: .trailing, tail: true, radius: radius)
        #expect(bubble.boundingBox.integral == expected.boundingBox.integral)
        #expect(abs(bubble.boundingBox.maxY - rect.maxY) < 1)
        // A rounded corner leaves the frame's corner outside the outline.
        #expect(!bubble.contains(CGPoint(x: 1, y: 1)))
        #expect(bubble.contains(CGPoint(x: 130, y: 100)))
    }

    @Test func cornersGrowContinuously() {
        let rect = CGRect(x: 0, y: 0, width: 300, height: 220)
        var previousCut: CGFloat = 0
        for step in 1...10 {
            let r = 20 * CGFloat(step) / 10
            let path = ConversationPhotoFlight.outline(in: rect, radius: r, side: .leading, tailed: false)
            // How far along the top edge the corner starts.
            var cut: CGFloat = 0
            while cut < 60, !path.contains(CGPoint(x: cut + 0.5, y: 0.5)) { cut += 0.5 }
            #expect(cut >= previousCut)
            previousCut = cut
        }
        #expect(previousCut > 4)
    }
}

/// Letting go of a dragged photo, Messages' Quick Look flies it back from
/// the lift itself: one frame after the finger leaves, the photo has
/// already covered 17% of the way to its bubble (iOS 26.5, 60 fps, fitted
/// start within a frame of the lift). Ours started the spring at the first
/// frame of the dismissal transition, about 30 ms after the lift.
@Suite struct PhotoDragReleaseTimingTests {
    @Test func closeSpringStartsAtTheLift() {
        let lift: Double = 10.000
        let firstFrame: Double = 10.033
        let start = ConversationPhotoFlight.closeStart(lift: lift, firstFrame: firstFrame)
        #expect(start == lift)
        // One frame later the photo has left: 4.5% at omega 19.4 is visible.
        let p = ConversationPhotoFlight.progress(at: firstFrame + 1.0 / 60 - start, omega: ConversationPhotoFlight.closeOmega)
        #expect(p > 0.1)
    }

    @Test func closeButtonStartsAtTheFirstFrame() {
        #expect(ConversationPhotoFlight.closeStart(lift: nil, firstFrame: 5) == 5)
        // A stale lift (a drag that sprang back long before) is ignored.
        #expect(ConversationPhotoFlight.closeStart(lift: 1, firstFrame: 5) == 5)
    }

    // MARK: The close, from the iPhone recording

    /// Frames after the lift against the share of the size change done, for
    /// a video let go of a slow drag and a photo closed by a flick. Both
    /// pass 1 (the media lands smaller than its bubble) and come back.
    @Test func closingSizeLandsALittleSmallThenSettlesAsMessagesDoes() {
        let drag: [(frame: Double, done: Double)] = [
            (2.5, 0.34), (4.5, 0.57), (6.5, 0.80), (8.5, 0.94), (10.5, 1.04), (12.5, 1.09), (16.5, 1.09), (20.5, 1.05), (24.5, 1.02),
        ]
        let flick: [(frame: Double, done: Double)] = [
            (3.5, 0.47), (5.5, 0.68), (7.5, 0.85), (9.5, 0.96), (11.5, 1.02), (13.5, 1.06), (16.5, 1.07), (20.5, 1.05), (23.5, 1.03),
        ]
        for point in drag + flick {
            let ours = Double(ConversationPhotoFlight.closeSizeProgress(at: point.frame / 60))
            #expect(abs(ours - point.done) < 0.04, "frame \(point.frame): \(ours) against \(point.done)")
        }
        // The dip: 9% past the bubble's size, a quarter second after the lift.
        var peak = (time: 0.0, value: CGFloat(0))
        for frame in 1...60 {
            let value = ConversationPhotoFlight.closeSizeProgress(at: Double(frame) / 60)
            if value > peak.value { peak = (Double(frame) / 60, value) }
        }
        #expect(abs(peak.value - 1.086) < 0.01)
        #expect(abs(peak.time - 0.25) < 0.03)
        #expect(ConversationPhotoFlight.closeSizeProgress(at: 0) == 0)
        #expect(ConversationPhotoFlight.closeSizeProgress(at: ConversationPhotoFlight.closeSettleTime) == 1)
        // The last frame before it lands is within a point of a 100 pt change.
        #expect(abs(ConversationPhotoFlight.closeSizeProgress(at: ConversationPhotoFlight.closeSettleTime - 0.001) - 1) < 0.011)
        #expect(abs(ConversationPhotoFlight.closeSettleTime - 0.53) < 0.02)
        #expect(ConversationPhotoFlight.closeSettleTime >= ConversationPhotoFlight.settleTime(omega: ConversationPhotoFlight.closeOmega))
    }

    /// A video let go 192 pt down and 38 pt right of its bubble's center,
    /// moving down 540 pt a second (the recording, in points): the center
    /// closes in sideways from rest and keeps going down past the bubble's
    /// center before it comes back.
    @Test func closingCenterKeepsTheFingersVelocity() {
        let to = CGRect(x: 59, y: 587, width: 291, height: 187)
        let from = CGRect(x: to.midX + 38 - 186, y: to.midY - 13 - 120, width: 372, height: 240)
        let velocity = CGPoint(x: 0, y: 540)
        // Frames after the lift: how far the center still is from the bubble's, sideways.
        let sideways: [(frame: Double, left: CGFloat)] = [(2.5, 33), (4.5, 21), (6.5, 15), (8.5, 11), (10.5, 7), (12.5, 4), (14.5, 2.5)]
        for point in sideways {
            let frame = ConversationPhotoFlight.closeFrame(from: from, to: to, velocity: velocity, at: point.frame / 60)
            #expect(abs(frame.midX - to.midX - point.left) < 3, "frame \(point.frame): \(frame.midX - to.midX)")
        }
        // Down: 1 pt past the bubble's center at 2.5 frames, 4 pt at 4.5, 3 pt at 6.5 (measured 1, 4, 3).
        let down: [(frame: Double, past: CGFloat)] = [(2.5, 1), (4.5, 4), (6.5, 3)]
        for point in down {
            let frame = ConversationPhotoFlight.closeFrame(from: from, to: to, velocity: velocity, at: point.frame / 60)
            #expect(abs(frame.midY - to.midY - point.past) < 2.5, "frame \(point.frame): \(frame.midY - to.midY)")
        }
        // From rest the center never leaves the line between the two centers.
        var last = from.midY
        for frame in 0...40 {
            let y = ConversationPhotoFlight.closeFrame(from: from, to: to, at: Double(frame) / 60).midY
            #expect(y >= last - 0.001 && y <= to.midY + 0.001)
            last = y
        }
        #expect(ConversationPhotoFlight.closeFrame(from: from, to: to, velocity: CGPoint(x: 900, y: 2500), at: ConversationPhotoFlight.closeSettleTime) == to)
        #expect(ConversationPhotoFlight.closeFrame(from: from, to: to, at: 0).midY == from.midY)
        // A wild velocity is capped, so the media never flies off the screen.
        let wild = ConversationPhotoFlight.closeFrame(from: from, to: to, velocity: CGPoint(x: 0, y: 90_000), at: 0.05)
        let capped = ConversationPhotoFlight.closeFrame(from: from, to: to, velocity: CGPoint(x: 0, y: ConversationPhotoFlight.maxReleaseSpeed), at: 0.05)
        #expect(wild == capped)
    }

    /// A drag let go too early (54 pt down, the finger moving back up 480 pt
    /// a second): frames after the lift against how far the video's center
    /// still is from rest. It comes back without passing its place.
    @Test func cancelledDragSpringsBackWithTheFingersVelocity() {
        let measured: [(frame: Double, left: CGFloat)] = [(1.5, 42), (3.5, 26), (5.5, 15), (7.5, 8), (9.5, 5), (12.5, 2)]
        for point in measured {
            let ours = ConversationPhotoFlight.cancelOffset(CGPoint(x: 0, y: 54), velocity: CGPoint(x: 0, y: -480), at: point.frame / 60)
            #expect(abs(ours.y - point.left) < 4, "frame \(point.frame): \(ours.y) against \(point.left)")
            #expect(ours.x == 0)
        }
        var last: CGFloat = 54
        for frame in 0...30 {
            let y = ConversationPhotoFlight.cancelOffset(CGPoint(x: 0, y: 54), velocity: CGPoint(x: 0, y: -480), at: Double(frame) / 60).y
            #expect(y <= last + 0.001 && y >= -0.001)
            last = y
        }
        #expect(ConversationPhotoFlight.cancelOffset(CGPoint(x: 20, y: 54), velocity: .zero, at: 0) == CGPoint(x: 20, y: 54))
        #expect(ConversationPhotoFlight.cancelOffset(CGPoint(x: 20, y: 54), velocity: CGPoint(x: 300, y: 900), at: ConversationPhotoFlight.cancelSettleTime) == .zero)
        // The shrink and the veil come back on the same spring, from rest.
        #expect(ConversationPhotoFlight.cancelRemaining(at: 0) == 1)
        #expect(abs(ConversationPhotoFlight.cancelRemaining(at: 0.1) - 0.41) < 0.02)
        #expect(ConversationPhotoFlight.cancelRemaining(at: ConversationPhotoFlight.cancelSettleTime) == 0)
        #expect(ConversationPhotoFlight.cancelSettleTime < 0.5)
    }

    /// The veil's spring is the old close spring: the transcript's text is
    /// back to 42% at 4.5 frames, 70 to 76% at 8.5 and 87 to 91% at 12.5.
    @Test func closingVeilFollowsTheCloseSpring() {
        let omega = ConversationPhotoFlight.closeOmega
        #expect(abs(ConversationPhotoFlight.progress(at: 4.5 / 60, omega: omega) - 0.42) < 0.03)
        #expect(abs(ConversationPhotoFlight.progress(at: 8.5 / 60, omega: omega) - 0.73) < 0.04)
        #expect(abs(ConversationPhotoFlight.progress(at: 12.5 / 60, omega: omega) - 0.89) < 0.03)
    }

    /// Opening, the picture fades in as it grows: 11%, 22%, 35 to 57%, 70%
    /// on frames 1.3 to 4.3 of the recording, the spring's own progress.
    /// Closing, the bubble's content is as visible as the transcript.
    @Test func mediaFadesWithItsFlight() {
        let omega = ConversationPhotoFlight.openOmega
        let measured: [(frame: Double, opacity: Double)] = [(1.3, 0.11), (2.3, 0.22), (3.3, 0.42), (4.3, 0.70), (6.3, 0.80), (8.3, 0.90), (10.3, 0.95)]
        for point in measured {
            let p = ConversationPhotoFlight.progress(at: point.frame / 60, omega: omega)
            #expect(abs(Double(ConversationPhotoFlight.openOpacity(progress: p)) - point.opacity) < 0.14, "frame \(point.frame)")
        }
        #expect(ConversationPhotoFlight.openOpacity(progress: 0) == 0)
        #expect(ConversationPhotoFlight.openOpacity(progress: 1) == 1)
        #expect(ConversationPhotoFlight.openOpacity(progress: 1.2) == 1)
        // Released 189 pt down the veil is 62% opaque: the poster shows at 38% (40% measured).
        let veil = ConversationPhotoFlight.dragPresentation(translation: 189)
        #expect(abs(ConversationPhotoFlight.closeOpacity(veil: veil) - 0.40) < 0.03)
        #expect(ConversationPhotoFlight.closeOpacity(veil: 1) == 0)
        #expect(ConversationPhotoFlight.closeOpacity(veil: 0) == 1)
    }

    /// iOS 27 flies the picture opaque both ways (Aziz's recording of 2026-12-15 shows it visible
    /// all the way back; only the page around it was wrong). Faded as on iOS 26, Close blanked the
    /// screen for its first frames, where the veil is whole, and the picture only showed again at
    /// its bubble. iOS 26 keeps Quick Look's fades.
    @Test func thePictureIsOpaqueTheWholeWayOnIOS27() {
        #expect(!ConversationPhotoViewerLayout.flightFades(.topBar27))
        #expect(ConversationPhotoViewerLayout.flightFades(.quickLook26))
        for step in 0...10 {
            let share = CGFloat(step) / 10
            #expect(ConversationPhotoFlight.closeOpacity(veil: share, style: .topBar27) == 1, "veil \(share)")
            #expect(ConversationPhotoFlight.openOpacity(progress: share, style: .topBar27) == 1, "progress \(share)")
            #expect(ConversationPhotoFlight.closeOpacity(veil: share, style: .quickLook26) == ConversationPhotoFlight.closeOpacity(veil: share))
            #expect(ConversationPhotoFlight.openOpacity(progress: share, style: .quickLook26) == ConversationPhotoFlight.openOpacity(progress: share))
        }
        // Close from rest: the veil is whole on the first frame. iOS 26 shows nothing of the bubble's
        // content yet; iOS 27 shows the whole picture.
        #expect(ConversationPhotoFlight.closeOpacity(veil: 1, style: .quickLook26) == 0)
        #expect(ConversationPhotoFlight.closeOpacity(veil: 1, style: .topBar27) == 1)
    }

    /// An opaque flight shows a video's play button and poster only as much as it is at the bubble:
    /// none of them full screen (the playing frame is there), all of them at the bubble.
    @Test func aVideosBubbleContentComesAndGoesWithTheFlight() {
        #expect(ConversationPhotoFlight.bubbleContentOpacity(progress: 0, opening: false) == 0)
        #expect(ConversationPhotoFlight.bubbleContentOpacity(progress: 1, opening: false) == 1)
        #expect(ConversationPhotoFlight.bubbleContentOpacity(progress: 0, opening: true) == 1)
        #expect(ConversationPhotoFlight.bubbleContentOpacity(progress: 1, opening: true) == 0)
        #expect(abs(ConversationPhotoFlight.bubbleContentOpacity(progress: 0.25, opening: false) - 0.25) < 0.0001)
        #expect(abs(ConversationPhotoFlight.bubbleContentOpacity(progress: 0.25, opening: true) - 0.75) < 0.0001)
        // The size spring passes its end; the share never leaves 0...1.
        #expect(ConversationPhotoFlight.bubbleContentOpacity(progress: 1.09, opening: false) == 1)
        #expect(ConversationPhotoFlight.bubbleContentOpacity(progress: -0.1, opening: true) == 1)
    }
}
