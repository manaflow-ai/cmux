#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxMetalListCore
import CoreGraphics

// The Metal list's own state at a pose (`pose`'s `metal_frame`): a still that differs between the lists says whether the
// Metal frame itself differs. The collapsed dark still drew the selected folded header's glass twice (Metal (63,124,181),
// old (52,92,129): 1 - (1 - 0.474)^2 of its tint) while the pose's last frame still placed the rows where they stood
// before the fold, so the pose could not say which frame was on screen.
extension SidebarListBenchSubject {
    func metalFrameState() -> [String: Any] {
        guard let metal = list.metal else { return [:] }
        let engine = metal.view.engine
        let last = engine.lastFrame
        var state: [String: Any] = [
            "canvas_hidden": metal.canvas.isHiddenOrHasHiddenAncestor, "view_hidden": metal.view.isHidden,
            "realizes_rows": metal.realizesRows, "wants_frame": metal.view.surface.wantsFrame, "has_motion": engine.hasMotion,
            "last_time": last.time, "now": engine.now, "offset": last.offset, "last_rows": Self.rowsLine(last),
        ]
        // The frame the Metal list draws now, rendered offscreen: each header's middle, premultiplied RGBA (alpha is the coat).
        let current = engine.probeFrame(at: engine.now)
        state["now_rows"] = Self.rowsLine(current)
        if let image = metal.view.surface.renderImage(current) {
            let scale = Double(image.height) / max(1, Double(current.viewportSize.height))
            state["header_pixels"] = list.displayed.rows.prefix(8).compactMap { row -> String? in
                guard case .group = row.key, let placed = current.rows.first(where: { $0.id == SidebarMetalRow.id(row.key) })
                else { return nil }
                let x = Int(100 * scale), y = Int((Double(placed.origin.y) + Double(placed.display.height) / 2) * scale)
                return "\(row.key)@\(y): \(Self.pixel(image, x: x, y: y))"
            }
        }
        return state
    }

    private static func rowsLine(_ frame: ListFrame) -> [String] {
        frame.rows.prefix(12).map { row in
            "\(row.id)@\(Int(row.origin.y.rounded())) op=\(String(format: "%.2f", Double(row.opacity))) items=\(row.display.items.count)"
        }
    }

    /// The premultiplied RGBA of `image`'s pixel at `x`, `y` (top-left origin); empty when it can't be read.
    static func pixel(_ image: CGImage, x: Int, y: Int) -> [Int] {
        guard x >= 0, y >= 0, x < image.width, y < image.height, let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return [] }
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
            return true
        }
        return drawn ? bytes.map(Int.init) : []
    }
}
#endif
