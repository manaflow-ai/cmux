#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// Web bodies are measured before they scroll in (the renderer's one off-screen measurer, from the table's
/// prefetch), so a row comes in at its own height and its web view's paint never resizes it. Before, a web row
/// came in at an estimate (`FeedRowLayout.webEstimate`) and changed height when its web view painted: 200.3 pt to
/// 174.3 pt for a two-line math body, moving every row under it. In the bound suite (serialized with it: its
/// teardown check counts every Feed the suite made).
extension FeedWebEngineBoundTests {
    /// A web row the table prefetches (about a screen ahead of a scroll) is measured then, so it scrolls in at
    /// its own height: when its web view attaches and paints, the row does not change height.
    @Test func aRowPrefetchedAheadScrollsInAtItsHeight() async throws {
        await Self.withRig(rows: 60, "prefetch") { rig in
            let table = rig.table
            Self.renderer.resetPeak()
            let target = 40
            let paths = (34 ... 46).map { IndexPath(row: $0, section: 1) }
            rig.list.tableView(table, prefetchRowsAt: paths)
            // The measurer works through them while the reader stays where they are.
            await Self.idle(rig.window, seconds: 4)
            let measuredPeak = Self.renderer.census
            rig.list.scrollTo(id: "m\(target)", animated: false)
            await Self.idle(rig.window, seconds: 0.05)
            let path = IndexPath(row: target, section: 1)
            let arrived = table.rectForRow(at: path).height
            // It settles, its web view attaches, renders and reports its height.
            await Self.idle(rig.window, seconds: 2.5)
            let attached = table.cellForRow(at: path).map(Self.holdsWebView) ?? false
            let settledHeight = table.rectForRow(at: path).height
            Self.report("prefetch", "arrived=\(arrived) settled=\(settledHeight) attached=\(attached) measure{\(measuredPeak)}")
            #expect(attached, "the row on screen holds no web view after it settled")
            #expect(abs(arrived - settledHeight) <= 0.5, "the row scrolled in at \(arrived) pt and changed to \(settledHeight) pt when its web body painted")
            #expect(measuredPeak.peak <= Self.bound)
        }
    }

    /// While the Feed moves (a drag, a fling, an animated jump such as the screenshot rig's `scrollTo(id:)`), a row
    /// the table already sized keeps its height when its body's measured height arrives; it takes it once the Feed
    /// is still, the reader's row held. Before, each measured height resized its row under the moving list: UIKit's
    /// animated jump to stress-4 then ended rows past it in 5 of 8 launches (base, and the bound without measuring
    /// ahead: 0 of 14).
    @Test func aSizedRowKeepsItsHeightWhileTheFeedMoves() async throws {
        // Bodies the renderer has not measured (no earlier test's height), so they are measured while it moves.
        await Self.withRig(rows: 60, "moving", salt: " (\(UUID().uuidString.prefix(8)))") { rig in
            let table = rig.table
            // The rows on screen have painted (a web view's own height is not what this is about).
            await Self.wait(seconds: 8) { Self.onScreenCells(table).allSatisfy { Self.webHost(in: $0)?.isPainted == true } }
            await Self.idle(rig.window, seconds: 0.3)
            // Rows below the screen, sized now at their estimates, then prefetched: their bodies are measured while
            // the Feed moves a point a frame, as a slow drag does.
            let rows = (8 ..< 32).map { IndexPath(row: $0, section: 1) }
            func heights() -> [CGFloat] { rows.map { table.rectForRow(at: $0).height } }
            let sized = heights()
            rig.list.tableView(table, prefetchRowsAt: rows)
            var changed: [String] = []
            var movingFrames = 0
            for _ in 0 ..< 90 {
                table.contentOffset.y += 1
                rig.window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                guard !rig.list.rowsSettled else { continue }
                movingFrames += 1
                for (i, (a, b)) in zip(sized, heights()).enumerated() where abs(a - b) > 0.25 && !changed.contains(where: { $0.hasPrefix("m\(i + 8) ") }) {
                    changed.append("m\(i + 8) \(a)->\(b) at frame \(movingFrames)")
                }
            }
            // Still: the held heights go in.
            await Self.idle(rig.window, seconds: 1.5)
            let resized = zip(sized, heights()).filter { abs($0 - $1) > 0.25 }.count
            Self.report("moving", "movingFrames=\(movingFrames) changedWhileMoving=\(changed.count) resizedOnceStill=\(resized) \(changed.prefix(4).joined(separator: "; "))")
            #expect(movingFrames > 60, "the Feed was not moving (\(movingFrames) frames)")
            #expect(changed.isEmpty, "\(changed.count) sized rows changed height while the Feed moved: \(changed.prefix(6).joined(separator: "; "))")
            #expect(resized > 0, "no measured height went in once the Feed was still")
        }
    }

    /// What a row on screen shows of its body: the web view's drawing or the text fallback, the height that needs
    /// (the body's measured height; the fallback's text at the body's width) and the height the row gives it.
    static func bodyFit(_ cell: UITableViewCell, in table: UITableView) -> (web: Bool, needs: CGFloat, has: CGFloat, inCell: Bool)? {
        guard let host = webHost(in: cell), let markdown = (cell as? FeedRowCell)?.layout?.key.item.markdown else { return nil }
        let width = host.bounds.width
        let needs: CGFloat
        if host.isPainted {
            needs = renderer.cachedHeight(markdown: markdown, style: .body, width: width) ?? host.bounds.height
        } else {
            let label = host.subviews.compactMap { $0 as? UILabel }.first
            needs = label.map { ceil($0.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) } ?? 0
        }
        // The body never reaches past its row: a row's drawing stays in its own cell (each clips), never on the next.
        let frame = host.convert(host.bounds, to: table)
        return (host.isPainted, needs, host.bounds.height, frame.maxY <= cell.frame.maxY + 0.5 && frame.minY >= cell.frame.minY - 0.5)
    }

    /// While a measured height waits for the Feed to be still (`resizeMeasured`), the row shows its body at the
    /// height it has: the text fallback (no web view attaches while the Feed moves) laid out within it, never cut
    /// off at the row's end and never drawn over the next row. A drag over rows measured ahead whose real heights
    /// differ from the ones they show, recorded frame by frame.
    /// `lines`: bodies of short math lines (a list), whose stand-in text is taller than their estimate and whose
    /// drawing is taller still; else two-line prose, estimated taller than it draws.
    @Test(arguments: [false, true]) func aRowWaitingForItsHeightShowsItsBodyWhole(_ lines: Bool) async throws {
        let tag = UUID().uuidString.prefix(8)
        let salt = lines ? " (\(tag))\n" + (1 ... 7).map { "- $x_{\($0)} = \($0)$" }.joined(separator: "\n") + "\n" : " (\(tag))"
        let name = lines ? "held-fit-lines" : "held-fit"
        await Self.withRig(rows: 60, name, salt: salt) { rig in
            let table = rig.table
            await Self.wait(seconds: 8) { Self.onScreenCells(table).allSatisfy { Self.webHost(in: $0)?.isPainted == true } }
            await Self.idle(rig.window, seconds: 0.3)
            let rows = (6 ..< 30).map { IndexPath(row: $0, section: 1) }
            rows.forEach { _ = table.rectForRow(at: $0) }
            rig.list.tableView(table, prefetchRowsAt: rows)
            // id -> (frame, height shown, what shows, fit) for each frame the Feed moves.
            var seen: [(frame: Int, id: String, height: CGFloat, web: Bool, needs: CGFloat, has: CGFloat, inCell: Bool, onRect: Bool)] = []
            // What the window drew every 30th frame, and where each row on screen was (the frame strip).
            var shots: [(frame: Int, image: UIImage, rows: [(id: String, rect: CGRect)])] = []
            var frame = 0
            let start = Date()
            for _ in 0 ..< 300 {
                table.contentOffset.y += 6
                rig.window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                guard !rig.list.rowsSettled else { continue }
                frame += 1
                if frame % 30 == 1 {
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    let image = UIGraphicsImageRenderer(bounds: rig.window.bounds, format: format).image { context in
                        rig.window.layer.render(in: context.cgContext)
                    }
                    let shown = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.map { path in
                        ("m\(path.row)", table.convert(table.rectForRow(at: path), to: rig.window))
                    }
                    shots.append((frame, image, shown))
                }
                for path in table.indexPathsForVisibleRows ?? [] where path.section == 1 {
                    let rect = table.rectForRow(at: path)
                    guard rect.intersects(table.bounds), let cell = table.cellForRow(at: path),
                          let id = (cell as? FeedRowCell)?.layout?.key.item.id, let fit = Self.bodyFit(cell, in: table) else { continue }
                    seen.append((frame, id, rect.height, fit.web, fit.needs, fit.has, fit.inCell, abs(cell.frame.minY - rect.minY) < 1 && abs(cell.frame.height - rect.height) < 1))
                }
            }
            let dragSeconds = Date().timeIntervalSince(start)
            await Self.idle(rig.window, seconds: 1.5)
            // Each row's height once still: a row shown at another height while it moved was waiting for its own.
            var still: [String: CGFloat] = [:]
            // Row i is event m<i> (newest first).
            for row in 0 ..< 60 { still["m\(row)"] = table.rectForRow(at: IndexPath(row: row, section: 1)).height }
            // And once still: the rows at their own heights (frame 0 in the strip).
            do {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let image = UIGraphicsImageRenderer(bounds: rig.window.bounds, format: format).image { rig.window.layer.render(in: $0.cgContext) }
                let shown = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.map { ("m\($0.row)", table.convert(table.rectForRow(at: $0), to: rig.window)) }
                shots.append((0, image, shown))
            }
            let waiting = seen.filter { abs($0.height - (still[$0.id] ?? $0.height)) > 0.25 }
            let waitingRows = Set(waiting.map(\.id))
            let cut = seen.filter { $0.needs > $0.has + 1 }
            let over = seen.filter { !$0.inCell || !$0.onRect }
            var tsv = "frame\tid\theight\tstill\tweb\tneeds\thas\tinCell\tonRect\n"
            for s in seen { tsv += "\(s.frame)\t\(s.id)\t\(s.height)\t\(still[s.id] ?? -1)\t\(s.web)\t\(s.needs)\t\(s.has)\t\(s.inCell)\t\(s.onRect)\n" }
            Attachment.record(tsv, named: "webbound-\(name)-frames.tsv")
            // The strip: each frame with its rows outlined, orange for a row waiting for its measured height
            // (its height shown, then once still), green for one at its own.
            let cellWidth = rig.window.bounds.width, cellHeight = rig.window.bounds.height
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let strip = UIGraphicsImageRenderer(size: CGSize(width: cellWidth * CGFloat(shots.count), height: cellHeight + 28), format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: cellWidth * CGFloat(shots.count), height: cellHeight + 28))
                for (i, shot) in shots.enumerated() {
                    let x = CGFloat(i) * cellWidth
                    shot.image.draw(at: CGPoint(x: x, y: 28))
                    ((shot.frame == 0 ? "still, 1.5 s later" : "moving, frame \(shot.frame)") as NSString).draw(at: CGPoint(x: x + 8, y: 4), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 16), .foregroundColor: UIColor.black])
                    for row in shot.rows {
                        let height = row.rect.height, final = still[row.id] ?? height
                        let waits = abs(height - final) > 0.25
                        let box = row.rect.offsetBy(dx: x, dy: 28).insetBy(dx: 2, dy: 1)
                        (waits ? UIColor.systemOrange : UIColor.systemGreen).setStroke()
                        let path = UIBezierPath(rect: box)
                        path.lineWidth = waits ? 4 : 2
                        path.stroke()
                        let tag = waits ? "\(row.id) \(Int(height.rounded()))→\(Int(final.rounded())) pt" : row.id
                        (tag as NSString).draw(at: CGPoint(x: box.maxX - (waits ? 150 : 44), y: box.minY + 4),
                                               withAttributes: [.font: UIFont.boldSystemFont(ofSize: 13), .foregroundColor: waits ? UIColor.systemOrange : UIColor.systemGreen,
                                                                .backgroundColor: UIColor.white.withAlphaComponent(0.85)])
                    }
                }
            }
            if let png = strip.pngData() { Attachment.record(png, named: "webbound-\(name)-strip.png") }
            Self.report(name, "frames=\(frame) drag=\(String(format: "%.2f", dragSeconds))s samples=\(seen.count) waitingSamples=\(waiting.count) waitingRows=\(waitingRows.count) "
                + "cut=\(cut.count) cutWaiting=\(cut.filter { s in waiting.contains { $0.frame == s.frame && $0.id == s.id } }.count) over=\(over.count) "
                + "examples: \(waiting.prefix(3).map { "\($0.id)@\($0.frame) \($0.height)->\(still[$0.id] ?? -1) needs=\($0.needs) has=\($0.has)" }.joined(separator: "; "))")
            #expect(waitingRows.count > 0, "no row on screen waited for its measured height while the Feed moved")
            #expect(cut.isEmpty, "\(cut.count) frames showed a row's body cut off at its end: \(cut.prefix(4).map { "\($0.id)@\($0.frame) needs \($0.needs) has \($0.has) web=\($0.web)" }.joined(separator: "; "))")
            #expect(over.isEmpty, "\(over.count) frames drew a row's body outside its row: \(over.prefix(4).map { "\($0.id)@\($0.frame)" }.joined(separator: "; "))")
        }
    }
}
#endif
