#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// Web bodies' measured heights reach their rows only while the Feed is still: held while it moves (or a jump to
/// the top lands), then applied in one update once it settles, their layouts built off the main thread, with the
/// reader's place kept by #66322's rule. In the bound suite (serialized with it: its teardown check counts every
/// Feed the suite made).
extension FeedWebEngineBoundTests {
    /// Moves the Feed a point and back, so it counts as moving until it settles again.
    static func nudge(_ rig: Rig) {
        rig.table.contentOffset.y += 1
        rig.table.contentOffset.y -= 1
    }

    /// Where row `id` starts in the window, and its height.
    static func place(_ rig: Rig, _ id: String) -> (y: CGFloat, height: CGFloat)? {
        guard let row = Int(id.dropFirst()) else { return nil }
        let rect = rig.table.rectForRow(at: IndexPath(row: row, section: 1))
        return (rig.table.convert(rect, to: rig.window).minY, rect.height)
    }

    // MARK: The reader's place

    /// One settle batch with rows above the screen, the row being read (the first on screen, its own body grown)
    /// and rows below: the reader's row stays where it is on screen, and every row takes its new height. Where a row
    /// is drawn is read from its cell (what the reader sees), never from the table's row rects: asking the table for
    /// a row's rect above the screen makes it measure rows it had only estimated, which moves the rows it shows.
    @Test func aSettleBatchKeepsTheReadersRowWhereItIs() async {
        await Self.withRig(rows: 40, "reader") { rig in
            let table = rig.table, list = rig.list
            // Read down to m12 a screen at a time, so every row above it has been on screen and drawn, then m12's top
            // at the screen's top.
            while table.rectForRow(at: IndexPath(row: 12, section: 1)).minY - table.adjustedContentInset.top > table.contentOffset.y + 1 {
                let target = table.rectForRow(at: IndexPath(row: 12, section: 1)).minY - table.adjustedContentInset.top
                table.setContentOffset(CGPoint(x: 0, y: min(target, table.contentOffset.y + 500)), animated: false)
                await Self.settled(rig.window, list)
            }
            @MainActor func drawn(_ id: String) -> CGRect? {
                Self.cellFor(rig, id).map { $0.convert($0.bounds, to: rig.window) }
            }
            guard let reader = drawn("m12") else {
                Issue.record("no reader row")
                return
            }
            let changed = ["m8", "m11", "m12", "m14", "m15"]
            let onScreen = changed.filter { drawn($0) != nil }
            let before = Dictionary(uniqueKeysWithValues: onScreen.compactMap { id in drawn(id).map { (id, $0.height) } })
            let batchesBefore = Self.settleBatches(list)
            // Their bodies are measured taller while the Feed moves: held, then applied at once when it settles. Every
            // body here is two lines: the reader's body height stands for each (m8's row is above the screen).
            Self.nudge(rig)
            let body = Self.cellFor(rig, "m12").flatMap { Self.webHost(in: $0) }?.bounds.height ?? 100
            for (index, id) in changed.enumerated() { list.rowWebHeight(id, body + CGFloat(40 + 20 * index)) }
            var samples: [CGFloat] = []
            var log: [String] = []
            await Self.wait(seconds: 5, in: rig.window) {
                let y = drawn("m12")?.minY
                if let y { samples.append(y) }
                log.append("y=\(y.map { "\(Int($0))" } ?? "-") off=\(Int(table.contentOffset.y)) settled=\(list.rowsSettled) held=\(Self.heldHeights(list)) b=\(Self.settleBatches(list) ?? -1) h=\(onScreen.map { "\($0):\(Int(drawn($0)?.height ?? -1))" }) cells=\(table.visibleCells.compactMap { c in (c as? FeedRowCell)?.layout.map { "\($0.key.item.id)@\(Int(c.frame.minY))/\(Int(c.frame.height))" } })")
                return onScreen.allSatisfy { id in (drawn(id)?.height ?? 0) > (before[id] ?? .infinity) + 30 }
            }
            let after = drawn("m12")
            let grown = onScreen.filter { (drawn($0)?.height ?? 0) > (before[$0] ?? .infinity) + 30 }
            let moved = samples.map { abs($0 - reader.minY) }.max() ?? 0
            let batches = Self.settleBatches(list).flatMap { now in batchesBefore.map { now - $0 } }
            // The row above the screen took its height too (read last: the table measures what it asks about).
            let aboveHeight = table.rectForRow(at: IndexPath(row: 8, section: 1)).height
            Attachment.record(log.joined(separator: "\n") + "\n--- trace\n" + (table.accessibilityValue ?? ""), named: "webbound-reader-log.txt")
            Self.report("reader", "readerY \(reader.minY)->\(after?.minY ?? -1) maxMove=\(moved) onScreen=\(onScreen) grown=\(grown.count)/\(onScreen.count) m8=\(aboveHeight) batches=\(batches.map(String.init) ?? "-") samples=\(samples.count)")
            #expect(onScreen.count == 4, "rows on screen of the batch: \(onScreen) (m8 above the screen, the rest on it)")
            #expect(grown.count == onScreen.count, "\(onScreen.count - grown.count) rows on screen never took their measured heights")
            #expect(aboveHeight > 174 + 30, "the row above the screen kept \(aboveHeight) pt")
            #expect(moved <= 0.5, "the reader's row moved \(moved) pt on screen while the heights went in")
            if let batches { #expect(batches == 1, "the held heights went in \(batches) updates, not one") }
        }
    }

    /// The row the screen's top edge cuts takes a new web height at rest, its change on screen (its body's end): the
    /// row being read, the first whose top is on screen, keeps its top, and the cut row grows or shrinks above it,
    /// the rule an apply keeps (``FeedListController/readerRow(changing:)``). #70023 r3 M1: the settle batch kept the
    /// cut row's own top instead, so its held height going in at rest moved the row being read by the change
    /// (FeedArrivalShiftUITests' Fling pressure84 at 6aedbb8d: "rest still ... screen -26.0 ... size -26.0 [resize 1
    /// reader]"). Red before the fix: m13 moved by the change.
    @Test func aCutRowsHeightGoingInAtRestKeepsTheRowBeingReadInPlace() async {
        await Self.withRig(rows: 40, "cut-row") { rig in
            let table = rig.table, list = rig.list
            @MainActor func rowTop(_ row: Int) -> CGFloat {
                table.rectForRow(at: IndexPath(row: row, section: 1)).minY - table.adjustedContentInset.top
            }
            // Down to m12 a screen at a time (every row above drawn), then m12's top 40 pt above the screen's top: the
            // top edge cuts it, and m13 is the first row whose top is on screen.
            while rowTop(12) > table.contentOffset.y + 1 {
                table.setContentOffset(CGPoint(x: 0, y: min(rowTop(12), table.contentOffset.y + 500)), animated: false)
                await Self.settled(rig.window, list)
            }
            table.setContentOffset(CGPoint(x: 0, y: rowTop(12) + 40), animated: false)
            await Self.settled(rig.window, list)
            @MainActor func drawn(_ id: String) -> CGRect? {
                Self.cellFor(rig, id).map { $0.convert($0.bounds, to: rig.window) }
            }
            let screenTop = table.convert(CGPoint(x: 0, y: table.contentOffset.y + table.adjustedContentInset.top), to: rig.window).y
            guard let cut0 = drawn("m12"), let read0 = drawn("m13"), cut0.minY < screenTop - 30, cut0.maxY > screenTop + 0.5,
                  read0.minY >= screenTop - 0.5 else {
                Issue.record("m12 is not the row the top edge cuts with m13 read below it: m12=\(String(describing: drawn("m12"))) m13=\(String(describing: drawn("m13"))) top=\(screenTop)")
                return
            }
            // Its body drawn 26 pt shorter (taller when it is short), measured while the Feed moves: held, applied at
            // rest. The change is at the body's shorter end, on screen: the case the settle kept the cut row's top for.
            guard let host = Self.cellFor(rig, "m12").flatMap({ Self.webHost(in: $0) }) else {
                Issue.record("m12 has no web body")
                return
            }
            let body = host.bounds.height
            let change: CGFloat = body > 60 ? -26 : 26
            let changeAt = host.convert(host.bounds, to: rig.window).minY + min(body, body + change)
            #expect(changeAt > screenTop + 0.5, "m12's change starts above the screen (\(changeAt) against \(screenTop)): not the case")
            Self.nudge(rig)
            list.rowWebHeight("m12", body + change)
            var readTops: [CGFloat] = []
            await Self.wait(seconds: 5, in: rig.window) {
                if let y = drawn("m13")?.minY { readTops.append(y) }
                return abs((drawn("m12")?.height ?? cut0.height) - cut0.height) > 10
            }
            await Self.frames(rig.window, 4)
            if let y = drawn("m13")?.minY { readTops.append(y) }
            guard let cut1 = drawn("m12"), let read1 = drawn("m13") else {
                Issue.record("m12 or m13 left the screen")
                return
            }
            let readMoved = readTops.map { abs($0 - read0.minY) }.max() ?? 0
            let grew = cut1.height - cut0.height
            Self.report("cut-row", "change=\(change) grew=\(grew) cutTop \(cut0.minY)->\(cut1.minY) readTop \(read0.minY)->\(read1.minY) maxReadMove=\(readMoved) samples=\(readTops.count)")
            #expect(abs(grew) > 10, "m12 never took its new height (\(grew) pt)")
            #expect(readMoved <= 0.5, "the row being read (m13) moved \(readMoved) pt on screen when the cut row's height went in at rest")
            #expect(abs((cut1.minY - cut0.minY) + grew) <= 1, "the cut row's top moved \(cut1.minY - cut0.minY) pt for its \(grew) pt change: it should change above m13")
        }
    }

    static func cellFor(_ rig: Rig, _ id: String) -> UITableViewCell? {
        guard let row = Int(id.dropFirst()) else { return nil }
        return rig.table.cellForRow(at: IndexPath(row: row, section: 1))
    }

    // MARK: The settle frame

    /// The frame a settle batch goes in, six rows on screen at once, costs the main thread less than a frame: the
    /// layouts are built off it first, then applied in one update.
    @Test func aSettleBatchOfSixRowsCostsTheMainThreadLessThanAFrame() async {
        await Self.withRig(rows: 40, "settle-frame") { rig in
            let table = rig.table, list = rig.list
            let ids = Self.onScreenCells(table).compactMap { ($0 as? FeedRowCell)?.layout?.key.item.id }.prefix(6)
            let before = Dictionary(uniqueKeysWithValues: ids.compactMap { id in Self.place(rig, id).map { (id, $0.height) } })
            Self.nudge(rig)
            for (index, id) in ids.enumerated() {
                guard let cell = Self.cellFor(rig, id), let host = Self.webHost(in: cell) else { continue }
                list.rowWebHeight(id, host.bounds.height + CGFloat(30 + 10 * index))
            }
            // Still from here: frame by frame until the heights have gone in.
            let frames = await Self.driveFrames(rig, frames: 40) { _ in 0 }
            let applied = frames.filter { $0.resized > 0 }
            let grown = ids.filter { (Self.place(rig, $0)?.height ?? 0) > (before[$0] ?? .infinity) + 20 }
            let worst = applied.map(\.cpuMs).max() ?? 0
            let budget = 1000.0 / 60
            Self.report("settle-frame", "rows=\(ids.count) grown=\(grown.count) applyFrames=\(applied.count) rowsPerFrame=\(applied.map(\.resized)) cpuMs=\(applied.map { String(format: "%.2f", $0.cpuMs) }) worst=\(String(format: "%.2f", worst))")
            #expect(grown.count == ids.count, "\(ids.count - grown.count) rows never took their measured heights")
            #expect(applied.count == 1, "the heights went in over \(applied.count) frames, not one")
            #expect(worst <= budget, "the settle frame's main thread worked \(String(format: "%.1f", worst)) ms (frame \(String(format: "%.1f", budget)) ms)")
        }
    }

    // MARK: A body taller than its row

    /// What a row on screen shows of its body: the web view's drawing or the text fallback, the height that needs
    /// (the body's drawn height; the fallback's text at the body's width) and the height the row gives it.
    static func bodyFit(_ cell: UITableViewCell, in table: UITableView) -> (web: Bool, needs: CGFloat, has: CGFloat, inCell: Bool)? {
        guard let host = webHost(in: cell) else { return nil }
        let width = host.bounds.width
        let needs: CGFloat
        if host.isPainted {
            needs = drawnHeight(host) ?? host.bounds.height
        } else {
            let label = host.subviews.compactMap { $0 as? UILabel }.first
            needs = label.map { ceil($0.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) } ?? 0
        }
        // The body never reaches past its row: a row's drawing stays in its own cell (each clips), never on the next.
        let frame = host.convert(host.bounds, to: table)
        return (host.isPainted, needs, host.bounds.height, frame.maxY <= cell.frame.maxY + 0.5 && frame.minY >= cell.frame.minY - 0.5)
    }

    /// While its measured height waits for the Feed to be still, a row shows its body at the height it has: a drawing
    /// taller than that stays hidden behind the text stand-in (laid out within the row), never cut off at the row's
    /// end and never drawn over the next row. A reader's drag (bursts with pauses that end as soon as rows take web
    /// views, so their heights arrive while it moves again), recorded frame by frame, with a frame strip.
    /// `lines`: bodies of short math lines (a list), whose drawing is taller than its estimate; else two-line prose.
    /// Five lines keep the text stand-in under the collapsed body's cap (224 pt, Show more past 252) on a 402 pt
    /// phone: with seven, the stand-in (263 pt) and the drawing (308 pt) are both cut to the cap there, so the row's
    /// height never changes while it waits and the case shows nothing.
    @Test(arguments: [false, true]) func aRowWaitingForItsHeightShowsItsBodyWhole(_ lines: Bool) async throws {
        let tag = UUID().uuidString.prefix(8)
        let salt = lines ? " (\(tag))\n" + (1 ... 5).map { "- $x_{\($0)} = \($0)$" }.joined(separator: "\n") + "\n" : " (\(tag))"
        let name = lines ? "held-fit-lines" : "held-fit"
        await Self.withRig(rows: 60, name, salt: salt) { rig in
            let table = rig.table, list = rig.list
            var seen: [(frame: Int, id: String, height: CGFloat, web: Bool, needs: CGFloat, has: CGFloat, inCell: Bool, onRect: Bool, held: Int)] = []
            var shots: [(frame: Int, image: UIImage, rows: [(id: String, rect: CGRect)])] = []
            var frame = 0, phase = 0, inPhase = 0
            var heldWhileMoving = 0
            let burst = 20, pauses = 6
            func shot(_ label: Int) {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let image = UIGraphicsImageRenderer(bounds: rig.window.bounds, format: format).image { rig.window.layer.render(in: $0.cgContext) }
                let shown = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }.map { ("m\($0.row)", table.convert(table.rectForRow(at: $0), to: rig.window)) }
                shots.append((label, image, shown))
            }
            while phase <= pauses * 2, frame < 600 {
                inPhase += 1
                let moving: Bool
                if phase % 2 == 0 {
                    // A burst: 20 frames, and until a measured height has waited for the Feed once, up to 80 (on a
                    // loaded host a web view can take longer than a burst to draw, and its height would come while still).
                    moving = inPhase <= burst || (heldWhileMoving == 0 && inPhase <= burst * 4)
                    if !moving { phase += 1; inPhase = 0 }
                } else {
                    // Still until the rows on screen take web views, then on at once.
                    let attached = list.rowsSettled && Self.onScreenCells(table).contains(where: Self.holdsWebView)
                    moving = attached || inPhase >= 40
                    if moving { phase += 1; inPhase = 1 }
                }
                if moving { table.contentOffset.y += 18 }
                await Self.frames(rig.window, 1)
                frame += 1
                let held = Self.heldHeights(list)
                if moving, held > 0 { heldWhileMoving += 1 }
                if moving, frame % 25 == 1 { shot(frame) }
                for path in table.indexPathsForVisibleRows ?? [] where path.section == 1 {
                    let rect = table.rectForRow(at: path)
                    guard rect.intersects(table.bounds), let cell = table.cellForRow(at: path),
                          let id = (cell as? FeedRowCell)?.layout?.key.item.id, let fit = Self.bodyFit(cell, in: table) else { continue }
                    seen.append((frame, id, rect.height, fit.web, fit.needs, fit.has, fit.inCell,
                                 abs(cell.frame.minY - rect.minY) < 1 && abs(cell.frame.height - rect.height) < 1, held))
                }
            }
            await Self.settled(rig.window, list)
            var still: [String: CGFloat] = [:]
            for row in 0 ..< 60 { still["m\(row)"] = table.rectForRow(at: IndexPath(row: row, section: 1)).height }
            shot(0)
            let waiting = seen.filter { abs($0.height - (still[$0.id] ?? $0.height)) > 0.25 }
            let waitingRows = Set(waiting.map(\.id))
            let hiddenTaller = seen.filter { !$0.web && abs($0.height - (still[$0.id] ?? $0.height)) > 0.25 && (still[$0.id] ?? 0) > $0.height }
            let cut = seen.filter { $0.needs > $0.has + 1 }
            let over = seen.filter { !$0.inCell || !$0.onRect }
            var tsv = "frame\tid\theight\tstill\tweb\tneeds\thas\tinCell\tonRect\theld\n"
            for s in seen { tsv += "\(s.frame)\t\(s.id)\t\(s.height)\t\(still[s.id] ?? -1)\t\(s.web)\t\(s.needs)\t\(s.has)\t\(s.inCell)\t\(s.onRect)\t\(s.held)\n" }
            Attachment.record(tsv, named: "webbound-\(name)-frames.tsv")
            // The strip: each frame with its rows outlined, orange for a row waiting for its measured height (its
            // height shown, then once still), green for one at its own.
            let cellWidth = rig.window.bounds.width, cellHeight = rig.window.bounds.height
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let strip = UIGraphicsImageRenderer(size: CGSize(width: cellWidth * CGFloat(shots.count), height: cellHeight + 28), format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: cellWidth * CGFloat(shots.count), height: cellHeight + 28))
                for (i, shot) in shots.enumerated() {
                    let x = CGFloat(i) * cellWidth
                    shot.image.draw(at: CGPoint(x: x, y: 28))
                    ((shot.frame == 0 ? "still, settled" : "moving, frame \(shot.frame)") as NSString).draw(at: CGPoint(x: x + 8, y: 4), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 16), .foregroundColor: UIColor.black])
                    for row in shot.rows {
                        let height = row.rect.height, final = still[row.id] ?? height
                        let waits = abs(height - final) > 0.25
                        let box = row.rect.offsetBy(dx: x, dy: 28).insetBy(dx: 2, dy: 1)
                        (waits ? UIColor.systemOrange : UIColor.systemGreen).setStroke()
                        let path = UIBezierPath(rect: box)
                        path.lineWidth = waits ? 4 : 2
                        path.stroke()
                        let label = waits ? "\(row.id) \(Int(height.rounded()))→\(Int(final.rounded())) pt" : row.id
                        (label as NSString).draw(at: CGPoint(x: box.maxX - (waits ? 150 : 44), y: box.minY + 4),
                                                 withAttributes: [.font: UIFont.boldSystemFont(ofSize: 13), .foregroundColor: waits ? UIColor.systemOrange : UIColor.systemGreen,
                                                                  .backgroundColor: UIColor.white.withAlphaComponent(0.85)])
                    }
                }
            }
            if let png = strip.pngData() { Attachment.record(png, named: "webbound-\(name)-strip.png") }
            Self.report(name, "frames=\(frame) samples=\(seen.count) heldWhileMoving=\(heldWhileMoving) waitingSamples=\(waiting.count) waitingRows=\(waitingRows.count) "
                + "standInForTaller=\(hiddenTaller.count) cut=\(cut.count) over=\(over.count) "
                + "examples: \(waiting.prefix(3).map { "\($0.id)@\($0.frame) \($0.height)->\(still[$0.id] ?? -1) web=\($0.web) needs=\($0.needs) has=\($0.has)" }.joined(separator: "; "))")
            #expect(heldWhileMoving > 0, "no measured height waited for the Feed to be still")
            #expect(waitingRows.count > 0, "no row on screen showed at a height other than its own while it waited")
            #expect(cut.isEmpty, "\(cut.count) frames showed a row's body cut off at its end: \(cut.prefix(4).map { "\($0.id)@\($0.frame) needs \($0.needs) has \($0.has) web=\($0.web)" }.joined(separator: "; "))")
            #expect(over.isEmpty, "\(over.count) frames drew a row's body outside its row: \(over.prefix(4).map { "\($0.id)@\($0.frame)" }.joined(separator: "; "))")
        }
    }
}
#endif
