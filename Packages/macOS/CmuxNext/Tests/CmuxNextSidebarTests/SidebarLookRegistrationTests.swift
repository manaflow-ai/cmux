import AppKit
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The sidebar's row views read a look tunable under one Observation registration each, armed by a paint. A plain
/// `withObservationTracking` registration has no cancel, so a released view left its registration on the tunable until
/// that tunable next changed (a Debug Settings look rarely does): one more per row view the list ever made.
///
/// The count is ``CancellableTracking/Count``: registrations alive that were armed under it. Each view holds one however
/// often it paints, and a released view (or a header handed to another group) leaves none.
@MainActor @Suite(.serialized)
struct SidebarLookRegistrationTests {
    private static let views = 200

    /// Runs `body` under a fresh counter, after `warm` ran outside it: one paint of a view of the kind arms what the
    /// first paint of any view arms for the whole process (the composite tokens' memos), which is not a view's.
    private static func counted(warm: () -> Void, _ body: (CancellableTracking.Count) -> Void) {
        warm()
        let count = CancellableTracking.Count()
        CancellableTracking.Count.$current.withValue(count) { body(count) }
    }

    @Test func aBadgeHoldsOneRegistrationAndAReleasedOneNone() {
        Self.counted(warm: { UnreadBadgeView(frame: NSRect(x: 0, y: 0, width: 20, height: 16)).updateLayer() }) { count in
            autoreleasepool {
                let badges = (0..<Self.views).map { _ in UnreadBadgeView(frame: NSRect(x: 0, y: 0, width: 20, height: 16)) }
                for _ in 0..<3 { badges.forEach { $0.updateLayer() } }
                print("unread badges: \(badges.count) painted 3 times, \(count.live) registrations")
                #expect(count.live == badges.count, "one registration a badge, however often it paints")
            }
            print("unread badges: released, \(count.live) registrations")
            #expect(count.live == 0, "a released badge's registration stayed on the look")
        }
    }

    @Test func aGroupLineHoldsOneRegistrationAndAReleasedOneNone() {
        Self.counted(warm: { GroupLineView().updateLayer() }) { count in
            autoreleasepool {
                let lines = (0..<Self.views).map { _ in GroupLineView() }
                for _ in 0..<3 { lines.forEach { $0.updateLayer() } }
                print("group lines: \(lines.count) painted 3 times, \(count.live) registrations")
                #expect(count.live == lines.count, "one registration a line, however often it paints")
            }
            print("group lines: released, \(count.live) registrations")
            #expect(count.live == 0, "a released line's registration stayed on the look")
        }
    }

    @Test func aGroupHeaderHoldsOneRegistrationUntilItIsReusedOrReleased() {
        Self.counted(warm: { GroupHeaderRowView(key: .group(GroupID("warm"))).updateLayer() }) { count in
            autoreleasepool {
                let headers = (0..<Self.views).map { GroupHeaderRowView(key: .group(GroupID("g\($0)"))) }
                for _ in 0..<3 { headers.forEach { $0.updateLayer() } }
                print("group headers: \(headers.count) painted 3 times, \(count.live) registrations")
                #expect(count.live == headers.count, "one registration a header, however often it paints")
                headers.forEach { $0.prepareForReuse(key: .group(GroupID("other"))) }
                print("group headers: handed to another group, \(count.live) registrations")
                #expect(count.live == 0, "a header handed to another group kept the last group's registration")
                headers.forEach { $0.updateLayer() }
                #expect(count.live == headers.count)
            }
            print("group headers: released, \(count.live) registrations")
            #expect(count.live == 0, "a released header's registration stayed on the look")
        }
    }

    @Test func faviconRenditionsHoldOneRegistrationAndReleasedOnesNone() throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let favicon = SidebarFavicon(try #require(context.makeImage()))
        Self.counted(warm: { _ = SidebarFaviconRenditions().drawing(favicon, side: 16, scale: 2, ground: 1) }) { count in
            autoreleasepool {
                let renditions = (0..<Self.views).map { _ in SidebarFaviconRenditions() }
                for _ in 0..<3 { renditions.forEach { _ = $0.drawing(favicon, side: 16, scale: 2, ground: 1) } }
                print("favicon renditions: \(renditions.count) drawn 3 times, \(count.live) registrations")
                #expect(count.live == renditions.count, "one registration a cache, however often it draws")
            }
            print("favicon renditions: released, \(count.live) registrations")
            #expect(count.live == 0, "released renditions' registration stayed on the favicon style")
        }
    }
}
