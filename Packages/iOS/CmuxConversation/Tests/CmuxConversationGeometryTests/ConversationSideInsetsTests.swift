import CmuxConversationGeometry
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing

/// iPhone Duo puts a vertical system bar about 84 pt wide on one side: the
/// right edge of the closed display (466 x 678) and of the inner display in
/// landscape, the left edge of the left app in Split View. It reaches the
/// conversation as a safe-area inset on that side alone. These pin two
/// things: with no side inset (every iPhone in portrait) each layout is
/// exactly the one it had before; with the bar on either side no control or
/// bubble reaches into it.
struct ConversationSideInsetsTests {
    /// Regular iPhones: width and system layout margin.
    static let phones: [(width: CGFloat, margin: CGFloat)] = [(375, 16), (402, 16), (440, 20)]
    /// The Duo's closed display and its bar on the right, then mirrored (Split View's left app).
    static let duoWidth: CGFloat = 466
    static let bar: CGFloat = 84
    static let duoSides: [ConversationSideInsets] = [
        ConversationSideInsets(left: 0, right: bar),
        ConversationSideInsets(left: bar, right: 0),
    ]

    /// The safe band's edges for `safe` at `width`.
    static func band(_ width: CGFloat, _ safe: ConversationSideInsets) -> ClosedRange<CGFloat> {
        safe.left...(width - safe.right)
    }

    /// `frame` lies wholly inside the band (it never intersects the bar).
    static func inside(_ frame: CGRect, _ width: CGFloat, _ safe: ConversationSideInsets) -> Bool {
        frame.minX >= safe.left - 0.0001 && frame.maxX <= width - safe.right + 0.0001
    }

    /// The system margin plus each side's safe inset, as UIKit reports a
    /// view controller's root `layoutMargins`.
    static func margins(_ system: CGFloat, _ safe: ConversationSideInsets) -> ConversationSideInsets {
        ConversationSideInsets(left: system + safe.left, right: system + safe.right)
    }

    // MARK: No side inset: today's frames

    @Test func transcriptColumnsWithEqualMarginsAreTheSingleMarginLayout() {
        for (width, m) in Self.phones {
            let columns = ConversationTranscriptColumns(width: width, margins: .uniform(m))
            #expect(columns.available == width - 2 * m)
            #expect(columns.incomingBodyLeading(avatarColumn: 0) == m)
            #expect(columns.incomingBodyLeading(avatarColumn: 36) == m + 36)
            #expect(columns.outgoingBodyTrailing() == width - m)
            #expect(columns.outgoingBodyTrailing(reserve: 32) == width - m - 32)
            #expect(columns.failedBadgeX(size: 24) == width - m - 24)
            for body: CGFloat in [40, 123.5, 278, 280.67] {
                #expect(columns.bubbleFrame(bodyWidth: body, tailWidth: 0, isOutgoing: true, y: 7, height: 40.33)
                    == CGRect(x: width - m - body, y: 7, width: body, height: 40.33))
                #expect(columns.bubbleFrame(bodyWidth: body, tailWidth: 0, isOutgoing: false, y: 7, height: 40.33)
                    == CGRect(x: m, y: 7, width: body, height: 40.33))
                #expect(columns.bubbleFrame(bodyWidth: body, tailWidth: 6, isOutgoing: false, avatarColumn: 36)
                    == CGRect(x: m + 36 - 6, y: 0, width: body + 6, height: 40))
            }
        }
    }

    @Test func centredRowsSelectionAndDrawerAreUnchangedWithoutSideInsets() {
        for (width, _) in Self.phones {
            // Dates, notices, system events: 16 pt in from each edge.
            #expect(ConversationTranscriptColumns.centeredLabelFrame(width: width, safe: .zero, sideInset: 16, y: 10, height: 18)
                == CGRect(x: 16, y: 10, width: width - 32, height: 18))
            // Select mode's Delete and Forward: 48 pt, centres 52 pt in.
            let bar = ConversationSelectionBarGeometry.buttonFrames(width: width, size: 48, centerInset: 52, safe: .zero)
            #expect(bar.leading == CGRect(x: 28, y: 0, width: 48, height: 48))
            #expect(bar.trailing == CGRect(x: width - 28 - 48, y: 0, width: 48, height: 48))
            // The swipe-left time, at rest, mid-swipe and fully out.
            for fraction: CGFloat in [0, 0.37, 1] {
                let old = width + TimestampDrawerLabelGeometry.restOutset
                    + (width - TimestampDrawerLabelGeometry.trailingInset - 52.3 - (width + TimestampDrawerLabelGeometry.restOutset)) * fraction
                #expect(TimestampDrawerLabelGeometry.minX(width: width, labelWidth: 52.3, fraction: fraction, safeRight: 0) == old)
            }
        }
        #expect(ConversationTranscriptColumns.selectionCircleX(selecting: true, safeLeft: 0) == 10)
        #expect(ConversationTranscriptColumns.selectionCircleX(selecting: false, safeLeft: 0) == -30)
    }

    @Test func longPressMenuIsUnchangedWithEqualInsets() {
        for (phoneWidth, phoneMargin) in Self.phones {
            let width = Double(phoneWidth), m = Double(phoneMargin)
            let previews: [(minX: Double, maxX: Double)] = [(16, 120), (230, width - m), (300, width - 2)]
            for preview in previews {
                for outgoing in [true, false] {
                    #expect(MessageMenuGeometry.menuX(previewMinX: preview.minX, previewMaxX: preview.maxX, isOutgoing: outgoing, width: width, menuWidth: 250, leftInset: m, rightInset: m)
                        == MessageMenuGeometry.menuX(previewMinX: preview.minX, previewMaxX: preview.maxX, isOutgoing: outgoing, width: width, menuWidth: 250, inset: m))
                    // The tapback capsule's old clamp: the 11 pt bar margin on both sides.
                    let barWidth = min(310, width - 11 * 2)
                    let old = outgoing ? max(11, preview.maxX - barWidth) : min(width - 11 - barWidth, preview.minX)
                    #expect(MessageMenuGeometry.tapbackBarX(previewMinX: preview.minX, previewMaxX: preview.maxX, isOutgoing: outgoing, width: width, barWidth: barWidth, leftMargin: 11, rightMargin: 11) == old)
                }
            }
            // The lifted bubble's old clamp.
            let rests: [Double] = [60, width / 2, width - 40]
            for rest in rests {
                let lifted: Double = 180
                let lo = m + lifted / 2, hi = width - m - lifted / 2
                #expect(MessageMenuGeometry.liftedCenterX(restMidX: rest, liftedWidth: lifted, width: width, leftInset: m, rightInset: m) == min(max(rest, lo), hi))
            }
        }
    }

    @Test func photoViewerDetailsHeaderAndEffectPickerAreUnchangedWithoutSideInsets() {
        for (width, _) in Self.phones {
            for style in [ConversationPhotoViewerLayout.Style.quickLook26, .zoom27] {
                #expect(ConversationPhotoViewerLayout.closeFrame(style, width: width, safeTop: 62, sides: .zero)
                    == ConversationPhotoViewerLayout.closeFrame(style, width: width, safeTop: 62))
                #expect(ConversationPhotoViewerLayout.shareFrame(style, width: width, safeTop: 62, bottom: 874, sides: .zero)
                    == ConversationPhotoViewerLayout.shareFrame(style, width: width, safeTop: 62, bottom: 874))
            }
            #expect(ConversationPhotoViewerLayout.shareFrame(.quickLook26, width: width, safeTop: 62, bottom: 874) == CGRect(x: width - 28 - 48, y: 874 - 76, width: 48, height: 48))
            #expect(ConversationPhotoViewerLayout.titleFrame(width: width, safeTop: 62, sides: .zero) == CGRect(x: 76, y: 62, width: width - 152, height: 44))
            #expect(ConversationPhotoViewerLayout.actionsFrame(bottom: 874, sides: .zero) == CGRect(x: 28, y: 874 - 52 - 24, width: 111, height: 48))

            for offset: CGFloat in [0, 40, 200] {
                let layout = ConversationDetailsHeaderGeometry.layout(width: width, safeTop: 62, offset: offset, showsTabs: true, isGroup: false, sides: .zero)
                let size = layout.avatar.width
                #expect(layout.avatar.minX == (width - size) / 2)
                #expect(layout.quickActions.minX == (width - layout.quickActions.width) / 2)
                #expect(layout.tabBar == CGRect(x: 0, y: layout.tabBar.minY, width: width, height: layout.tabBar.height))
            }
            let zoom = ConversationDetailsHeaderGeometry.zoomAlignmentRect(width: width, safeTop: 62, sides: .zero)
            #expect(zoom.midX == width / 2)

            let send = CGRect(x: width - 16 - 38, y: 800, width: 38, height: 28)
            let picker = EffectPickerGeometry(sendButton: send, width: width, safeTop: 62, effectCount: 4, sides: .zero)
            #expect(picker.title == CGRect(x: 20, y: 62 + 29, width: width - 40, height: 26.33))
            #expect(picker.segments == CGRect(x: (width - 240) / 2, y: 62 + 70, width: 240, height: 32))
            #expect(picker == EffectPickerGeometry(sendButton: send, width: width, safeTop: 62, effectCount: 4))
        }
    }

    @Test func conversationHeaderIsUnchangedWithoutSideInsets() {
        for (width, m) in Self.phones {
            let centerX = ConversationHeaderGeometry.centerX(midX: width / 2, safe: .zero)
            #expect(centerX == width / 2)
            #expect(ConversationHeaderGeometry.namePillCap(width: width, centerX: centerX, leftMargin: m, rightMargin: m) == width - 2 * (m + 60))
            #expect(ConversationHeaderGeometry.centeredCap(width: width, centerX: centerX, leftMargin: m, rightMargin: m, clearance: 44 + 8) == width - 2 * (m + 44 + 8))
            let compact = ConversationHeaderGeometry.compactLayout(width: width, safeTop: 0, nameSize: CGSize(width: 90, height: 20), chevronSize: CGSize(width: 8, height: 15), centerX: centerX)
            #expect(compact == ConversationHeaderGeometry.compactLayout(width: width, safeTop: 0, nameSize: CGSize(width: 90, height: 20), chevronSize: CGSize(width: 8, height: 15)))
        }
    }

    // MARK: The Duo's bar on one side

    @Test func transcriptBubblesAndBadgeStayOutOfTheBar() {
        let width = Self.duoWidth
        for safe in Self.duoSides {
            let columns = ConversationTranscriptColumns(width: width, margins: Self.margins(16, safe))
            // Sized against the band between the two margins, like Messages' 85 %.
            #expect(columns.available == width - 32 - Self.bar)
            for body in [CGFloat(40), 150, (0.85 * columns.available).rounded(.down)] {
                for outgoing in [true, false] {
                    for tail: CGFloat in [0, 6] {
                        let frame = columns.bubbleFrame(bodyWidth: body, tailWidth: tail, isOutgoing: outgoing)
                        #expect(Self.inside(frame, width, safe), "bubble \(frame) with bar \(safe)")
                    }
                }
                let grouped = columns.bubbleFrame(bodyWidth: body, tailWidth: 6, isOutgoing: false, avatarColumn: 36)
                #expect(Self.inside(grouped, width, safe))
                let failed = columns.bubbleFrame(bodyWidth: body, tailWidth: 6, isOutgoing: true, reserve: 32)
                #expect(Self.inside(failed, width, safe))
            }
            let badge = CGRect(x: columns.failedBadgeX(size: 24), y: 0, width: 24, height: 24)
            #expect(Self.inside(badge, width, safe))
            // Each side keeps its own 16 pt system margin from the band's edge.
            #expect(columns.incomingBodyLeading(avatarColumn: 0) == safe.left + 16)
            #expect(columns.outgoingBodyTrailing() == width - safe.right - 16)
        }
    }

    @Test func centredRowsSelectionAndDrawerStayOutOfTheBar() {
        let width = Self.duoWidth
        for safe in Self.duoSides {
            let label = ConversationTranscriptColumns.centeredLabelFrame(width: width, safe: safe, sideInset: 16, y: 10, height: 18)
            #expect(Self.inside(label, width, safe))
            #expect(label.midX == safe.midX(width: width))
            #expect(label.width == width - Self.bar - 32)

            let circle = CGRect(x: ConversationTranscriptColumns.selectionCircleX(selecting: true, safeLeft: safe.left), y: 0, width: 26, height: 26)
            #expect(Self.inside(circle, width, safe))

            let bar = ConversationSelectionBarGeometry.buttonFrames(width: width, size: 48, centerInset: 52, safe: safe)
            #expect(Self.inside(bar.leading, width, safe))
            #expect(Self.inside(bar.trailing, width, safe))
            #expect(bar.leading.minX == safe.left + 28)
            #expect(bar.trailing.maxX == width - safe.right - 28)

            // Fully out, the time ends 16.4 pt inside the bar; at rest it waits
            // past the screen's edge, never under the bar.
            let out = TimestampDrawerLabelGeometry.minX(width: width, labelWidth: 52.3, fraction: 1, safeRight: safe.right)
            #expect(Self.inside(CGRect(x: out, y: 0, width: 52.3, height: 14), width, safe))
            #expect(abs(out + 52.3 - (width - safe.right - TimestampDrawerLabelGeometry.trailingInset)) < 0.0001)
            #expect(TimestampDrawerLabelGeometry.minX(width: width, labelWidth: 52.3, fraction: 0, safeRight: safe.right) == width)
        }
    }

    @Test func longPressMenuTapbacksAndLiftStayOutOfTheBar() {
        let width = Self.duoWidth
        for safe in Self.duoSides {
            let columns = ConversationTranscriptColumns(width: width, margins: Self.margins(16, safe))
            let w = Double(width)
            let left = Double(16 + safe.left), right = Double(16 + safe.right)
            for outgoing in [true, false] {
                for body: CGFloat in [44, 160, 280] {
                    let preview = columns.bubbleFrame(bodyWidth: body, tailWidth: 0, isOutgoing: outgoing)
                    let minX = Double(preview.minX), maxX = Double(preview.maxX)
                    let menuX = MessageMenuGeometry.menuX(previewMinX: minX, previewMaxX: maxX, isOutgoing: outgoing, width: w, menuWidth: 250, leftInset: left, rightInset: right)
                    #expect(Self.inside(CGRect(x: CGFloat(menuX), y: 0, width: 250, height: 200), width, safe))

                    let barMarginLeft = Double(11 + safe.left), barMarginRight = Double(11 + safe.right)
                    let barWidth = min(310, w - barMarginLeft - barMarginRight)
                    let barX = MessageMenuGeometry.tapbackBarX(previewMinX: minX, previewMaxX: maxX, isOutgoing: outgoing, width: w, barWidth: barWidth, leftMargin: barMarginLeft, rightMargin: barMarginRight)
                    #expect(Self.inside(CGRect(x: CGFloat(barX), y: 0, width: CGFloat(barWidth), height: 52), width, safe))

                    let lifted = Double(preview.width) * 1.05
                    let center = MessageMenuGeometry.liftedCenterX(restMidX: Double(preview.midX), liftedWidth: lifted, width: w, leftInset: left, rightInset: right)
                    #expect(Self.inside(CGRect(x: CGFloat(center - lifted / 2), y: 0, width: CGFloat(lifted), height: 40), width, safe))
                }
            }
        }
    }

    @Test func photoViewerChromeStaysOutOfTheBar() {
        let width = Self.duoWidth
        for safe in Self.duoSides {
            for style in [ConversationPhotoViewerLayout.Style.quickLook26, .zoom27] {
                #expect(Self.inside(ConversationPhotoViewerLayout.closeFrame(style, width: width, safeTop: 24, sides: safe), width, safe))
                #expect(Self.inside(ConversationPhotoViewerLayout.shareFrame(style, width: width, safeTop: 24, bottom: 678, sides: safe), width, safe))
            }
            let title = ConversationPhotoViewerLayout.titleFrame(width: width, safeTop: 24, sides: safe)
            #expect(Self.inside(title, width, safe))
            #expect(title.midX == safe.midX(width: width))
            #expect(Self.inside(ConversationPhotoViewerLayout.actionsFrame(bottom: 678, sides: safe), width, safe))
        }
    }

    @Test func detailsHeaderEffectPickerAndConversationHeaderCentreOnTheBand() {
        let width = Self.duoWidth
        for safe in Self.duoSides {
            let mid = safe.midX(width: width)
            for offset: CGFloat in [0, 60] {
                let layout = ConversationDetailsHeaderGeometry.layout(width: width, safeTop: 24, offset: offset, showsTabs: true, isGroup: false, sides: safe)
                #expect(Self.inside(layout.avatar, width, safe))
                #expect(Self.inside(layout.quickActions, width, safe))
                #expect(abs(layout.avatar.midX - mid) < 0.0001)
                #expect(abs(layout.quickActions.midX - mid) < 0.0001)
                // The tab bar's background (the scroll edge pocket) stays full width.
                #expect(layout.tabBar.minX == 0 && layout.tabBar.width == width)
            }
            #expect(ConversationDetailsHeaderGeometry.zoomAlignmentRect(width: width, safeTop: 24, sides: safe).midX == mid)

            let send = CGRect(x: width - safe.right - 16 - 38, y: 600, width: 38, height: 28)
            let picker = EffectPickerGeometry(sendButton: send, width: width, safeTop: 24, effectCount: 4, sides: safe)
            #expect(Self.inside(picker.title, width, safe))
            #expect(Self.inside(picker.segments, width, safe))
            #expect(picker.segments.midX == mid)
            #expect(Self.inside(picker.track, width, safe))
            for dot in picker.dots { #expect(Self.inside(dot, width, safe)) }

            // The conversation header: avatar and pill centre on the band and
            // the widest pill keeps 60 pt clear of each side's button margin.
            let centerX = ConversationHeaderGeometry.centerX(midX: width / 2, safe: safe)
            #expect(centerX == mid)
            let leftMargin = 16 + safe.left, rightMargin = 16 + safe.right
            let cap = ConversationHeaderGeometry.namePillCap(width: width, centerX: centerX, leftMargin: leftMargin, rightMargin: rightMargin)
            #expect(cap > 0)
            #expect(centerX - cap / 2 >= leftMargin + 60 - 0.0001)
            #expect(centerX + cap / 2 <= width - rightMargin - 60 + 0.0001)
            let compact = ConversationHeaderGeometry.compactLayout(width: 951, safeTop: 0, nameSize: CGSize(width: 90, height: 20), chevronSize: CGSize(width: 8, height: 15), centerX: ConversationHeaderGeometry.centerX(midX: 951 / 2, safe: safe))
            #expect(Self.inside(compact.avatar.union(compact.chevron), 951, safe))
        }
    }

    @Test func sideInsetsHelpers() {
        let safe = ConversationSideInsets(left: 0, right: 84)
        #expect(safe.horizontal == 84)
        let band = safe.band(width: 466)
        #expect(band.minX == 0)
        #expect(band.width == 382)
        #expect(safe.midX(width: 466) == 191)
        #expect(safe.inset(CGRect(x: 0, y: 5, width: 466, height: 10)) == CGRect(x: 0, y: 5, width: 382, height: 10))
        #expect(ConversationSideInsets.uniform(16) == ConversationSideInsets(left: 16, right: 16))
        #expect(ConversationSideInsets.zero.inset(CGRect(x: 3, y: 4, width: 402, height: 9)) == CGRect(x: 3, y: 4, width: 402, height: 9))
    }
}
