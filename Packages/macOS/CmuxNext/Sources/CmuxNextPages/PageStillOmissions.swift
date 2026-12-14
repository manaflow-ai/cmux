public import AppKit
import CmuxNextWakeups
import CoreGraphics
public import WebKit

/// What no picture of a page that the app draws in its place shows: the agent chat's scroll rail.
///
/// The app shows a picture of a chat where its page will draw (a relaunch's last frame, a released page drawn again,
/// a reload's or a web swap's cover, a new document's cover), and the live page comes up under it or over it before
/// the picture goes. The chat page is clear over its ground, so where the two overlap both show: the picture's rail,
/// laid out at the size and prompt count of the moment it was taken, drew beside the live rail as a second column of
/// ticks, offset from the first (Leo, 2026-12-13: "the placeholder scroll rail is kinda bad sometimes because it
/// causes doubling ups.. maybe we should justnot have the scrol rail skeleton placeholder drawn"). The page's own
/// copy of the chat leaves the rail out
/// (webviews chatSnapshot/capture.ts, ThreadMinimap.tsx); this does the same for the app's pictures: every picture
/// of a page (``PageWebView/snapshot()``, ``PageWebView/clearAreaSnapshot()``, ``PageWebView/picture(maxPixelWidth:)``,
/// and a bare WebKit view's, ``WKWebView/stillWithoutOmissions()``) is taken with the rail's strip left clear, so only
/// the live rail ever draws.
public struct PageStillOmissions {
    public init() {}
    /// The parts a picture leaves out: the agent chat's scroll rail (webviews threadMinimap `.acpmux-minimap__rail`),
    /// and anything a page marks `data-cmux-still-omit`.
    static let selector = ".acpmux-minimap__rail, [data-cmux-still-omit]"
    /// The element a chat's drawn copy lives under (webviews chatSnapshot/shared.ts `SNAPSHOT_HOST_TAG`): its parts
    /// are in its shadow root, out of reach of a document query.
    static let copyHost = "cmux-chat-snapshot"
    /// CSS pixels around each part also left clear: a tick's hover growth and antialiased edge, and the point a
    /// Chromium picture's lifted rows can shift it by (``PageWebView/liftedRows(pixels:view:band:)``).
    static let margin = 2
    /// The longest a picture waits for the page to say where its parts are; past it the picture is taken whole. A page
    /// answers in a frame or two; one that does not (a page that froze meanwhile) must not hold its cover back.
    static let answerLimit: Duration = .milliseconds(250)

    /// The page script: each part's box with ``margin`` around it, as fractions of the viewport from its top left,
    /// `[x, y, width, height, ...]`; null when there is none.
    static let script = """
        const w = innerWidth, h = innerHeight;
        if (!(w > 0 && h > 0)) return null;
        const scopes = [document];
        for (const host of document.querySelectorAll(copyHost)) if (host.shadowRoot) scopes.push(host.shadowRoot);
        const boxes = [];
        for (const scope of scopes) for (const part of scope.querySelectorAll(selector)) {
          const r = part.getBoundingClientRect();
          if (!(r.width > 0 && r.height > 0)) continue;
          boxes.push((r.left - margin) / w, (r.top - margin) / h, (r.width + 2 * margin) / w, (r.height + 2 * margin) / h);
        }
        return boxes.length ? boxes : null;
        """

    /// The script's arguments.
    static var arguments: [String: Any] { ["selector": selector, "copyHost": copyHost, "margin": margin] }

    /// The boxes in a script's answer (``script``), as fractions of the picture from its top left, each kept inside it;
    /// none for anything else.
    nonisolated static func boxes(_ answer: Any?) -> [CGRect] {
        guard let values = answer as? [Any] else { return [] }
        let numbers = values.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard numbers.count == values.count, numbers.count % 4 == 0 else { return [] }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        return stride(from: 0, to: numbers.count, by: 4).compactMap { index in
            let box = CGRect(x: numbers[index], y: numbers[index + 1], width: numbers[index + 2], height: numbers[index + 3])
            guard box.width.isFinite, box.height.isFinite, box.minX.isFinite, box.minY.isFinite else { return nil }
            let kept = box.intersection(unit)
            return kept.isNull || kept.isEmpty ? nil : kept
        }
    }

    /// Where the page's parts are, read with `call` (a page script runner), or none once ``answerLimit`` passed.
    @MainActor
    static func boxes(_ call: @escaping @MainActor (_ body: String, _ arguments: [String: Any]) async -> Any?) async -> [CGRect] {
        let answer = OmissionsAnswer()
        return await withCheckedContinuation { (done: CheckedContinuation<[CGRect], Never>) in
            answer.done = done
            answer.bound.schedule(after: answerLimit) { @MainActor in answer.finish([]) }
            // task-owner: one page script per picture; its answer is dropped when the bound came first
            Task {
                let reply = await call(script, arguments)
                answer.finish(boxes(reply))
            }
        }
    }

    /// `image` with each of `boxes` (fractions of it from its top left) cleared, its other pixels as they were; `image`
    /// itself when there is nothing to clear or no bitmap could be made.
    nonisolated static func cleared(_ boxes: [CGRect], in image: CGImage) -> CGImage {
        guard !boxes.isEmpty, image.width > 0, image.height > 0 else { return image }
        // The picture's own color space when a bitmap with alpha can take it (an indexed or gray one cannot), else sRGB.
        let spaces = [image.colorSpace, CGColorSpace(name: CGColorSpace.sRGB)].compactMap { $0 }
        guard let context = spaces.lazy.compactMap({ space in
            CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }).first else { return image }
        let (width, height) = (CGFloat(image.width), CGFloat(image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        for box in boxes {
            // A bitmap context counts its rows from the bottom; the boxes count from the top.
            let pixels = CGRect(x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height)
            context.clear(pixels.integral)
        }
        return context.makeImage() ?? image
    }

    /// `image` with `boxes` cleared (``cleared(_:in:)``), drawn off the main actor, at its own point size.
    @MainActor
    static func omitting(_ boxes: [CGRect], from image: NSImage) async -> NSImage {
        guard !boxes.isEmpty, let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let size = image.size
        let shown = await Task.detached(priority: .userInitiated) { cleared(boxes, in: pixels) }.value
        return NSImage(cgImage: shown, size: size)
    }

    /// `image` with `boxes` cleared (``cleared(_:in:)``), drawn off the main actor.
    @MainActor
    static func omitting(_ boxes: [CGRect], from image: CGImage) async -> CGImage {
        guard !boxes.isEmpty else { return image }
        return await Task.detached(priority: .userInitiated) { cleared(boxes, in: image) }.value
    }
}

/// One wait for a page's parts (``PageStillOmissions``): the first of the answer and the bound ends it.
@MainActor
private final class OmissionsAnswer {
    var done: CheckedContinuation<[CGRect], Never>?
    let bound = DemandTimer(owner: "page.still-omissions.bound")

    func finish(_ boxes: [CGRect]) {
        guard let done else { return }
        self.done = nil
        bound.cancel()
        done.resume(returning: boxes)
    }
}

extension WKWebView {
    /// Where this view's page has parts no picture of it shows (``PageStillOmissions``).
    @MainActor
    public func stillOmissions() async -> [CGRect] {
        await PageStillOmissions.boxes { [weak self] body, arguments in
            try? await self?.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        }
    }

    /// A picture of the page as it draws now, its scroll rail left clear (``PageStillOmissions``); nil when there is none.
    @MainActor
    public func stillWithoutOmissions() async -> NSImage? {
        let boxes = await stillOmissions()
        guard let image = try? await takeSnapshot(configuration: nil) else { return nil }
        return await PageStillOmissions.omitting(boxes, from: image)
    }
}
