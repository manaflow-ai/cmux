#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CmuxConversationGeometry

@Suite struct ConversationVideoPreviewTests {
    /// Messages' play button in a 291 x 187 pt video bubble (3x recording):
    /// a disc 100 to 102 px across whose center is within 1 pt of the
    /// bubble's, and a triangle 41 px wide and 46 px tall, its box 3 px right
    /// of the disc's center.
    @Test func playButtonMatchesMessages() {
        let bubble = CGSize(width: 291, height: 187)
        let disc = ConversationVideoPreview.discFrame(in: bubble)
        #expect(abs(disc.width * 3 - 101) < 2)
        #expect(disc.width == disc.height)
        #expect(abs(disc.midX - bubble.width / 2) < 0.01)
        #expect(abs(disc.midY - bubble.height / 2) < 0.01)
        let glyph = ConversationVideoPreview.glyphFrame(inDisc: disc.width)
        #expect(abs(glyph.width * 3 - 41) < 1)
        #expect(abs(glyph.height * 3 - 46) < 1)
        #expect(abs((glyph.midX - disc.width / 2) * 3 - 3) < 0.5)
        #expect(abs(glyph.midY - disc.height / 2) < 0.01)
        // The rounded triangle's drawn extent is its box: the measured size is of what shows.
        let path = ConversationVideoPreview.glyphPath(in: glyph)
        let box = path.boundingBoxOfPath
        #expect(abs(box.minX - glyph.minX) < 0.01 && abs(box.maxX - glyph.maxX) < 0.01)
        #expect(abs(box.minY - glyph.minY) < 0.01 && abs(box.maxY - glyph.maxY) < 0.01)
        // It points right: the tip is on the middle row, the top-left corner is cut round.
        #expect(path.contains(CGPoint(x: glyph.maxX - 0.3, y: glyph.midY)))
        #expect(path.contains(CGPoint(x: glyph.minX + 0.3, y: glyph.midY)))
        #expect(!path.contains(CGPoint(x: glyph.maxX - 0.3, y: glyph.minY + 1)))
        #expect(!path.contains(CGPoint(x: glyph.minX + 0.1, y: glyph.minY + 0.1)))
    }

    /// The flight back draws the button with its bubble: twice the bubble, twice the disc.
    @Test func playButtonScalesWithItsBubble() {
        let disc = ConversationVideoPreview.discFrame(in: CGSize(width: 582, height: 374), scale: 2)
        #expect(disc.width == 68)
        #expect(disc.midX == 291)
        #expect(disc.midY == 187)
        let glyph = ConversationVideoPreview.glyphFrame(inDisc: 68)
        #expect(abs(glyph.width - 27.4) < 0.01)
        #expect(abs(glyph.midX - 34 - 2) < 0.01)
    }

    /// What the disc blurs: the middle of the poster, twice the disc across,
    /// whatever the poster's own size, and never outside the picture.
    @Test func discGathersThePosterUnderIt() {
        let tile = CGSize(width: 291, height: 187)
        let same = ConversationVideoPreview.backdropUnitRect(tile: tile, imageSize: CGSize(width: 2910, height: 1870))
        #expect(abs(same.midX - 0.5) < 0.001)
        #expect(abs(same.midY - 0.5) < 0.001)
        #expect(abs(same.width - 68.0 / 291) < 0.001)
        #expect(abs(same.height - 68.0 / 187) < 0.001)
        // A taller poster is cropped top and bottom by the fill: the same band of it, a smaller share.
        let tall = ConversationVideoPreview.backdropUnitRect(tile: tile, imageSize: CGSize(width: 291, height: 374))
        #expect(abs(tall.midY - 0.5) < 0.001)
        #expect(abs(tall.height - 68.0 / 374) < 0.001)
        // A tile smaller than the gathered area takes the whole picture.
        let tiny = ConversationVideoPreview.backdropUnitRect(tile: CGSize(width: 40, height: 40), imageSize: CGSize(width: 100, height: 100))
        #expect(tiny == CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(ConversationVideoPreview.backdropUnitRect(tile: .zero, imageSize: .zero) == CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(ConversationVideoPreview.discTint == 0.25)
    }

    /// Quick Look's video controls on a 440 pt wide screen (3x recording):
    /// play/pause 90 pt across on the video's center, the skips 64 pt across
    /// 117 pt to either side, and the scrubber capsule 21 pt in, 44 pt tall,
    /// 31 pt above the bottom controls.
    @Test func viewerControlsMatchQuickLook() {
        let center = CGPoint(x: 220, y: 478)
        let play = ConversationVideoViewerLayout.playFrame(center: center)
        #expect(play == CGRect(x: 175, y: 433, width: 90, height: 90))
        let back = ConversationVideoViewerLayout.skipFrame(center: center, direction: -1, width: 440)
        let forward = ConversationVideoViewerLayout.skipFrame(center: center, direction: 1, width: 440)
        #expect(back == CGRect(x: 220 - 117 - 32, y: 446, width: 64, height: 64))
        #expect(forward == CGRect(x: 220 + 117 - 32, y: 446, width: 64, height: 64))
        let scrubber = ConversationVideoViewerLayout.scrubberFrame(width: 440, controlsTop: 880)
        #expect(scrubber == CGRect(x: 21, y: 805, width: 398, height: 44))
        // A narrow screen pulls the skips in but never under the play button or off the screen.
        let narrow = ConversationVideoViewerLayout.skipFrame(center: CGPoint(x: 160, y: 300), direction: 1, width: 320)
        #expect(narrow.maxX <= 320 - 8)
        #expect(narrow.minX >= 160 + 45)
        // Side insets (a vertical system bar) move the scrubber inside the band.
        let inset = ConversationVideoViewerLayout.scrubberFrame(width: 440, controlsTop: 880, sides: ConversationSideInsets(left: 40, right: 0))
        #expect(inset.minX == 61)
        #expect(inset.maxX == 419)
    }

    @Test func clocksAndSkips() {
        #expect(ConversationVideoViewerLayout.clock(0) == "0:00")
        #expect(ConversationVideoViewerLayout.clock(8.9) == "0:08")
        #expect(ConversationVideoViewerLayout.clock(80) == "1:20")
        #expect(ConversationVideoViewerLayout.clock(3725) == "1:02:05")
        #expect(ConversationVideoViewerLayout.clock(-3) == "0:00")
        #expect(ConversationVideoViewerLayout.clock(.nan) == "0:00")
        #expect(ConversationVideoViewerLayout.clock(.infinity) == "0:00")
        #expect(ConversationVideoViewerLayout.skipTarget(from: 4, by: -10, duration: 8) == 0)
        #expect(ConversationVideoViewerLayout.skipTarget(from: 4, by: 10, duration: 8) == 8)
        #expect(ConversationVideoViewerLayout.skipTarget(from: 14, by: 10, duration: 80) == 24)
        #expect(ConversationVideoViewerLayout.skipTarget(from: 14, by: 10, duration: .nan) == 24)
    }
}

@Suite struct ConversationMediaShimmerTests {
    let tile = CGSize(width: 250, height: 180)

    /// The band starts and ends fully off the tile, lean included, so a
    /// sweep never pops in or out.
    @Test func bandStartsAndEndsOffTheTile() {
        let travel = ConversationMediaShimmer.travel(tile: tile)
        let half = ConversationMediaShimmer.bandSize(tile: tile).width / 2
        let lean = ConversationMediaShimmer.lean(tile: tile)
        #expect(travel.lowerBound + half + lean <= 0.001)
        #expect(travel.upperBound - half - lean >= tile.width - 0.001)
        #expect(ConversationMediaShimmer.bandSize(tile: tile).height == tile.height)
        // 30 degrees from upright: the top leads the bottom by 0.58 of the height.
        #expect(abs(lean * 2 / tile.height - 0.577) < 0.01)
        // About half the tile wide at half strength (the reference: 54%).
        #expect(abs(ConversationMediaShimmer.bandWidth / 2 - 0.54) < 0.03)
    }

    /// A steady sweep (the reference crosses at a constant 25 px a frame),
    /// then a rest off the trailing edge, then the same again.
    @Test func sweepIsSteadyThenRests() {
        let travel = ConversationMediaShimmer.travel(tile: tile)
        let sweep = ConversationMediaShimmer.sweepDuration
        #expect(ConversationMediaShimmer.bandCenter(at: 0, tile: tile) == travel.lowerBound)
        let quarter = ConversationMediaShimmer.bandCenter(at: sweep / 4, tile: tile)
        let half = ConversationMediaShimmer.bandCenter(at: sweep / 2, tile: tile)
        let threeQuarters = ConversationMediaShimmer.bandCenter(at: sweep * 3 / 4, tile: tile)
        #expect(abs((half - quarter) - (threeQuarters - half)) < 0.001)
        #expect(abs(half - tile.width / 2) < 0.001)
        for rest in [sweep, sweep + 0.2, ConversationMediaShimmer.period - 0.01] {
            #expect(ConversationMediaShimmer.bandCenter(at: rest, tile: tile) == travel.upperBound)
        }
        #expect(abs(ConversationMediaShimmer.bandCenter(at: ConversationMediaShimmer.period + sweep / 2, tile: tile) - half) < 0.001)
        #expect(ConversationMediaShimmer.sweepDuration < ConversationMediaShimmer.period)
        // The reference's band crosses in 0.67 s.
        #expect(abs(ConversationMediaShimmer.sweepDuration - 0.67) < 0.05)
    }

    @Test func stillUnderReduceMotionAndOffScreenHiddenWhenLoaded() {
        #expect(ConversationMediaShimmer.state(loading: true, onScreen: true, reduceMotion: false) == .sweeping)
        #expect(ConversationMediaShimmer.state(loading: true, onScreen: true, reduceMotion: true) == .still)
        #expect(ConversationMediaShimmer.state(loading: true, onScreen: false, reduceMotion: false) == .still)
        #expect(ConversationMediaShimmer.state(loading: true, onScreen: false, reduceMotion: true) == .still)
        for onScreen in [true, false] {
            for reduceMotion in [true, false] {
                #expect(ConversationMediaShimmer.state(loading: false, onScreen: onScreen, reduceMotion: reduceMotion) == .hidden)
            }
        }
        // Still: the band rests mid tile, where it reads as a soft sheen.
        #expect(ConversationMediaShimmer.stillCenter(tile: tile) == 125)
    }

    /// A lighter band in both appearances: faint on the dark fill, stronger on the light one.
    @Test func highlightIsVisibleInLightAndDark() {
        #expect(ConversationMediaShimmer.highlightOpacity(dark: true) > 0.04)
        #expect(ConversationMediaShimmer.highlightOpacity(dark: true) < 0.15)
        #expect(ConversationMediaShimmer.highlightOpacity(dark: false) > 0.3)
        #expect(ConversationMediaShimmer.highlightOpacity(dark: false) <= 1)
    }
}
