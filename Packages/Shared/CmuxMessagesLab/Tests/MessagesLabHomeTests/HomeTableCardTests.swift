import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MessagesLabHome

/// Tables in the Chief's replies (Leo 2026-10-20, "isn't this kind of ugly?"): a pipe table breaks
/// out of the bubble as a full-width card with real column widths, and an assignment table (design
/// PR / what it builds / who) is the Chief's plan card with owner chips, states and pull requests.
@Suite(.serialized) struct HomeTableCardTests {
    /// Chief chat message 137, 2026-10-20, as the Chief wrote it.
    static let reply = """
    I've handed out all six first PRs from the [nightly-train design](https://github.com/teamleaderleo/leo-workspace/pull/624). Nothing has landed yet.

    | Design PR | What it builds | Who |
    |---|---|---|
    | 1 + 2 | Lasting canary results, a planner for each night's build, and a workflow that reverts the newest change or bisects to find the bad one, plus the guard for promoting a build to main | **a12** (new; workspace "a12 · Nightly train and canary", group cmux-next app) |
    | 3 | A map from changed files to the tests that cover them, and fast checks for each change in the batch | a7, added to its ship-guard work |
    | 4 | A banner that offers the roll-back from [#22590](https://github.com/manaflow-ai/cmux/pull/22590) when a build was pulled | a4, once #22590 lands |
    | 5 | Canary checks that only report for the first week, then block bad builds, and a fix-forward run on every pull | **a13** (new; workspace "a13 · Train canary verification", group cmux-next app) |
    | 6 | An in-app engine that runs agent workflows, saves their steps and can resume them, plus a sidebar group for running workflows | **a14** (new; workspace "a14 · Native workflows runtime", group Agents & routing) |

    The design asked for a separate session for PR 6. I gave it to a14 instead, so it stays with the rest of the work.
    """

    init() {
        HomeMarkdownPolicy.install()
        HomePlanRowProvider.plan = .empty
        HomeTableRowProvider.reinstall()
    }

    static func table(_ text: String) -> HomeTable? {
        for case .table(let table, _) in HomeTableSplitter().segments(in: text) { return table }
        return nil
    }

    @Test func theReplysTableIsCutOutWithTheTextAroundIt() throws {
        let segments = HomeTableSplitter().segments(in: Self.reply)
        #expect(segments.count == 3)
        guard case .text(let before) = segments[0], case .table(let table, let raw) = segments[1], case .text(let after) = segments[2] else {
            Issue.record("expected text, table, text: \(segments)")
            return
        }
        #expect(before.contains("Nothing has landed yet."))
        #expect(after.contains("I gave it to a14 instead"))
        #expect(table.header == ["Design PR", "What it builds", "Who"])
        #expect(table.rows.count == 5)
        #expect(raw.hasPrefix("| Design PR |"))
        #expect(raw.hasSuffix("group Agents & routing) |"))
    }

    @Test func aTableInACodeFenceStaysCode() {
        let text = "```\n| a | b |\n|---|---|\n| 1 | 2 |\n```"
        #expect(HomeTableSplitter().segments(in: text) == [.text(text)])
    }

    @Test func pipesInCodeSpansAndEscapesStayInTheirCell() {
        let table = Self.table("| cmd | note |\n|:--|--:|\n| `a | b` | x \\| y |")
        #expect(table?.rows == [["`a | b`", "x | y"]])
        #expect(table?.alignments == [.leading, .trailing])
    }

    @Test func aLineWithPipesButNoDelimiterRowIsText() {
        #expect(Self.table("a | b\nc | d") == nil)
    }

    @Test func theReplysTableIsAPlanCard() throws {
        let table = try #require(Self.table(Self.reply))
        let card = try #require(HomePlanCard(table))
        #expect(card.rows.map(\.owner) == ["a12", "a7", "a4", "a13", "a14"])
        #expect(card.rows.map(\.key) == ["1 + 2", "3", "4", "5", "6"])
        #expect(card.rows[0].title.hasPrefix("Lasting canary results"))
        #expect(card.rows[0].ownerNote == "new; workspace \"a12 · Nightly train and canary\", group cmux-next app")
        #expect(card.rows[1].ownerNote == "added to its ship-guard work")
        #expect(card.rows[2].pullRequests == ["https://github.com/manaflow-ai/cmux/pull/22590"])
        #expect(card.rows[2].title == "A banner that offers the roll-back from #22590 when a build was pulled")
        // No status column: no state until the live plan has the step.
        #expect(card.states(in: .empty) == [nil, nil, nil, nil, nil])
    }

    @Test func theLivePlanGivesEachOwnersState() throws {
        let table = try #require(Self.table(Self.reply))
        let card = try #require(HomePlanCard(table))
        let plan = ChiefPlan(steps: [
            ChiefPlanStep(id: "a12", title: "Nightly train", owner: "a12", state: .working),
            ChiefPlanStep(id: "a4", title: "Updates", owner: "a4", state: .waitingOnCI,
                          pullRequests: [ChiefPlanPullRequest(url: "https://github.com/manaflow-ai/cmux/pull/22590", number: 22590)]),
            ChiefPlanStep(id: "a14", title: "Workflows", owner: "A14", state: .landed),
        ])
        #expect(card.states(in: plan) == [.working, nil, .waitingOnCI, nil, .landed])
    }

    @Test func aStatusColumnGivesTheWrittenState() throws {
        let table = try #require(Self.table("| Task | Owner | Status |\n|---|---|---|\n| Inspector | a10 | waiting on CI |\n| Pet dock | a11 | landed |\n| Docs | a5 | in progress |"))
        let card = try #require(HomePlanCard(table))
        #expect(card.rows.map(\.written) == [.waitingOnCI, .landed, nil])
        #expect(card.rows.map(\.title) == ["Inspector", "Pet dock", "Docs"])
    }

    @Test func aTableWithoutOwnersIsATableCard() throws {
        let table = try #require(Self.table("| Check | Time |\n|---|---|\n| guards | 4m |\n| swift test | 12m |"))
        #expect(HomePlanCard(table) == nil)
        guard case .custom(let part)? = HomeTableRowProvider.part(table, raw: "raw") else {
            Issue.record("no card")
            return
        }
        #expect(part.kind == HomeTableRowProvider.kind)
    }

    @Test func aColumnOfPaperSizesIsNotAPlan() throws {
        let table = try #require(Self.table("| Size | mm |\n|---|---|\n| A4 | 210 × 297 |\n| A3 | 297 × 420 |"))
        #expect(HomePlanCard(table) == nil)
    }

    @Test func aWrappedCellIsAsTallAsTheLinesItDraws() {
        let text = HomeTableGrid.attributed(HomeTableCell(markdown: "Lasting canary results, a planner for each night's build, and a workflow that reverts"),
                                            header: false)
        let lines = HomeCardDraw.lines(text, width: 60)
        #expect(lines.count >= 4)
        #expect(HomeTableGrid.textHeight(text, width: 60) == lines.reduce(0) { $0 + $1.height })
    }

    @Test func ownerIDsAreSubagentIdsOnly() {
        #expect(HomePlanCard.ownerID("a12") == "a12")
        #expect(HomePlanCard.ownerID("A7, added") == "a7")
        #expect(HomePlanCard.ownerID("a4b") == nil)
        #expect(HomePlanCard.ownerID("agent") == nil)
        #expect(HomePlanCard.ownerID("a") == nil)
    }

    @Test func theReplyMapsToTextThePlanCardAndText() {
        let parts = HomeMapping.parts(.text(Self.reply), markdown: true)
        let kinds = parts.map { part -> String in
            if case .custom(let c) = part { return c.kind }
            return "text"
        }
        #expect(kinds.filter { $0 == HomePlanRowProvider.kind }.count == 1)
        #expect(kinds.first == "text")
        #expect(kinds.last == "text")
        // Copy reads the table as written.
        let card = parts.compactMap { part -> CustomPart? in if case .custom(let c) = part { return c } else { return nil } }.first
        #expect(card.flatMap { HomePlanRowProvider.payload($0)?.raw }?.contains("| 3 | A map from changed files") == true)
    }

    @Test func peoplesTablesStayText() {
        let parts = HomeMapping.parts(.text("| a | b |\n|---|---|\n| 1 | 2 |"), markdown: false)
        #expect(!parts.contains { if case .custom = $0 { return true } else { return false } })
    }

    /// A gray PNG of `width` × `height` pixels in Home's media folder (where attachment pictures are written).
    static func picture(_ name: String, width: Int, height: Int) throws -> String {
        let folder = HomeMedia.directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.4, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let out = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, image, nil)
        #expect(CGImageDestinationFinalize(out))
        return url.path
    }

    /// Before and after shots in a table (the user, 2026-11-03, msg 19904: "i want to see the images, like how one
    /// might see in a github PR"): a cell's `![alt](cmux-attachment:<hash>)` draws that attachment's picture as a
    /// thumbnail in the cell, the row as tall as the thumbnail, and the attachment does not draw again below.
    @Test func aPictureInATableCellDrawsAsAThumbnailInTheCell() throws {
        let before = try Self.picture("table-before-\(UUID().uuidString).png", width: 800, height: 500)
        let after = try Self.picture("table-after-\(UUID().uuidString).png", width: 800, height: 500)
        let text = """
        The fix:

        | | Before | After |
        |---|---|---|
        | Light | ![before, light](cmux-attachment:h1) | ![after, light](cmux-attachment:h2) |
        | Dark | ![before, dark](cmux-attachment:h3) | done |
        """
        #expect(HomeMapping.tableAttachmentHashes(text) == ["h1", "h2", "h3"])
        let files = ["h1": before, "h2": after]
        let parts = HomeMapping.parts(.text(text), media: { files[$0] }, markdown: true)
        let card = try #require(parts.compactMap { part -> CustomPart? in if case .custom(let c) = part { return c } else { return nil } }.first)
        let payload = try #require(HomeTableRowProvider.payload(card))
        #expect(payload.table.pictures == ["cmux-attachment:h1": before, "cmux-attachment:h2": after])
        let grid = HomeTableGrid(payload.table, available: 700)
        #expect(grid.pictures[1][1].count == 1 && grid.pictures[1][2].count == 1)
        // h3 has no file yet: its alt text shows in its cell, no picture.
        #expect(grid.pictures[2][1].isEmpty)
        #expect(grid.cells[2][1].string == "[before, dark]")
        #expect(grid.cells[1][1].string.isEmpty)
        // The picture row is as tall as its thumbnail (400 × 250 points, fitted to its column, at most 180 tall).
        let thumbnail = HomeTableGrid.pictureSize(try #require(grid.pictures[1][1].first), width: grid.widths[1] - 2 * HomeTableGrid.cellPadX)
        #expect(thumbnail.height > 60 && thumbnail.height <= HomeTableGrid.pictureMaxHeight)
        #expect(grid.heights[1] >= thumbnail.height + 2 * HomeTableGrid.cellPadY)
        #expect(grid.heights[1] > grid.heights[2])
        // Its file arriving later is a new version of the card (it redraws with the thumbnail).
        let early = HomeMapping.parts(.text(text), media: { _ in nil }, markdown: true)
            .compactMap { part -> CustomPart? in if case .custom(let c) = part { return c } else { return nil } }.first
        #expect(early?.version != card.version)
    }

    /// The user, 2026-11-04, msg 21749 ("we need to improve before/after thing"): the Chief's before and after
    /// table showed "[before] [after]" in the real app. HomeMedia hands out a picture as its `file:` URL string
    /// (`HomeMedia.asset`, the form MessagesLab's bubbles read), not a bare path; the card must still find it.
    @Test func anAttachmentPictureAsHomeMediaGivesItDrawsInItsCell() throws {
        let before = try Self.picture("table-before-\(UUID().uuidString).png", width: 800, height: 500)
        let after = try Self.picture("table-after-\(UUID().uuidString).png", width: 800, height: 500)
        let text = """
        | Before | After |
        |---|---|
        | ![before](cmux-attachment:h1) | ![after](cmux-attachment:h2) |
        """
        let assets = ["h1": URL(fileURLWithPath: before).absoluteString, "h2": URL(fileURLWithPath: after).absoluteString]
        let parts = HomeMapping.parts(.text(text), media: { assets[$0] }, markdown: true)
        let card = try #require(parts.compactMap { part -> CustomPart? in if case .custom(let c) = part { return c } else { return nil } }.first)
        let grid = HomeTableGrid(try #require(HomeTableRowProvider.payload(card)).table, available: 700)
        #expect(grid.pictures[1][0].count == 1 && grid.pictures[1][1].count == 1)
        #expect(grid.cells[1][0].string.isEmpty && grid.cells[1][1].string.isEmpty)
    }

    @Test func columnsKeepTheirNaturalWidthsWhenTheyFit() {
        #expect(HomeTableColumns.widths(natural: [60, 200, 90], available: 600) == [60, 200, 90])
    }

    @Test func wideColumnsShareTheRoomNarrowOnesKeepTheirs() {
        let widths = HomeTableColumns.widths(natural: [70, 900, 500], available: 700)
        #expect(widths[0] == 70)
        #expect(widths.reduce(0, +) <= 700)
        // The wide ones in proportion to their natural widths.
        #expect(widths[1] > widths[2])
        #expect(widths[2] >= HomeTableColumns.minColumn)
    }

    @Test func theReplysTableIsAsWideAsTheChatNotTheBubble() throws {
        let table = try #require(Self.table(Self.reply))
        let grid = HomeTableGrid(table, available: 760)
        // A bubble is at most Fixture.maxTextWidth (358 pt); the card's What column alone is wider.
        #expect(grid.cardWidth > Fixture.maxTextWidth)
        #expect(grid.cardWidth <= 760)
        #expect(grid.widths[1] > grid.widths[0] && grid.widths[1] > grid.widths[2] / 2)
        // Five body rows and the header, each at least one line tall.
        #expect(grid.heights.count == 6)
        #expect(grid.heights.allSatisfy { $0 >= Fixture.bodyFont.pointSize })
    }

<<<<<<< Updated upstream
    /// Issue 66303: a card narrower than the row starts at the row's leading edge, like the Chief's text bubbles
    /// (it was centered in the row); one whose columns fill the row starts there too.
    @Test func aNarrowTableStartsAtTheLeadingEdgeAsAFullOneDoes() throws {
=======
    /// Leo 2026-11-22: "i dont know why we dont simply center tables in our agent chats." A card narrower
    /// than the row sits centered in it; one whose columns fill the row starts at its edge.
    @Test func aNarrowTableIsCenteredAndAFullOneStartsAtTheEdge() throws {
>>>>>>> Stashed changes
        let narrow = HomeTable(header: ["Agent", "State"], alignments: [.leading, .leading],
                               rows: [["a42", "building"], ["a49", "done"]], pictures: nil, loading: nil)
        let small = HomeTableGrid(narrow, available: 760)
        #expect(small.cardWidth < 760)
<<<<<<< Updated upstream
        #expect(small.cardOrigin(CGPoint(x: 10, y: 4)) == CGPoint(x: 10, y: 4))
        let wide = HomeTableGrid(try #require(Self.table(Self.reply)), available: 400)
        // Its columns share the row (each rounded down to a whole point): it fills the row.
        #expect(wide.cardWidth > 400 - 8)
        #expect(wide.cardOrigin(CGPoint(x: 10, y: 4)) == CGPoint(x: 10, y: 4))
=======
        #expect(abs(small.lead - (760 - small.cardWidth) / 2) <= 0.5)
        #expect(small.cardOrigin(CGPoint(x: 10, y: 4)) == CGPoint(x: 10 + small.lead, y: 4))
        let wide = HomeTableGrid(try #require(Self.table(Self.reply)), available: 400)
        // Its columns share the row (each rounded down to a whole point): it fills the row, so no real inset.
        #expect(wide.cardWidth > 400 - 8)
        #expect(wide.lead <= 2)
>>>>>>> Stashed changes
    }
}
