import Foundation

/// The `capture-pane` row ranges that read one pane's tmux history in bounded pieces.
///
/// A single `capture-pane -S -` answers with one `%begin`/`%end` block holding the
/// whole history, and the control stream treats a block over its size limit as a
/// broken stream. Reading the history as several smaller captures keeps every block
/// well under that limit. Rows are numbered the way tmux numbers them: `-1` is the
/// newest history row and `-historySize` the oldest.
///
/// tmux answers every chunk of a load back to back, so the plan also caps the total it
/// asks for. The caller measures a few of the newest rows first
/// (``sampleRows(historySize:paneWidth:)`` and ``bytesPerRow(sampledRows:)``) and passes
/// the bytes it can keep; the plan reads only the newest rows that are expected to fit.
/// That keeps a long, wide or colorful history from sending far more than the caller
/// keeps.
///
/// Every chunk starts at a row number, so no capture reads more than one chunk's rows
/// however much history grows before tmux runs it. Rows can still scroll into history
/// after the plan is made: the oldest chunk plans at most half a chunk of rows and starts
/// a full chunk above its end, so it also reads up to ``growthRows`` rows that arrived
/// late. When it comes back full, more may have arrived than that, and
/// ``oldestChunkMayHaveMissedRows(returnedRows:)`` says so. When the history is longer
/// than the plan reads (``maximumRows``, the byte budget, or ``maximumChunks`` on a very
/// wide pane) the oldest chunk starts at the cap instead and ``isTruncated`` says so.
///
/// ```swift
/// let plan = RemoteTmuxPaneHistoryPlan(
///     historySize: 5_000,
///     paneWidth: 200,
///     maximumCommandBlockBytes: 16_777_216,
///     maximumBytes: 12 * 1_024 * 1_024,
///     bytesPerRow: RemoteTmuxPaneHistoryPlan.bytesPerRow(sampledRows: newestRows) ?? 1
/// )
/// let commands = plan.chunks.map { "capture-pane -p -e -t %3 \($0.captureArguments)" }
/// ```
public struct RemoteTmuxPaneHistoryPlan: Equatable, Sendable {
    /// One `capture-pane -S <start> -E <end>` range.
    public struct Chunk: Equatable, Sendable {
        /// The `-S` row, a negative row number.
        public let start: String
        /// The `-E` row, a negative row number.
        public let end: String

        /// Creates a range from its `-S` and `-E` rows.
        /// - Parameter start: The first row, a negative row number.
        /// - Parameter end: The last row, a negative row number.
        public init(start: String, end: String) {
            self.start = start
            self.end = end
        }

        /// The `-S`/`-E` arguments for this range.
        public var captureArguments: String { "-S \(start) -E \(end)" }

        /// The most rows this range reads.
        public var rowCount: Int { max(0, (Int(end) ?? 0) - (Int(start) ?? 0) + 1) }
    }

    /// The most history rows one load plans to read. The oldest chunk also reads rows that
    /// scroll into history after the plan is made (``growthRows``), so a load can paint a
    /// few more rows than this without being truncated.
    public static let maximumRows = 100_000
    /// The most bytes one cell can take in `capture-pane -e` output. tmux 3.7 writes 55
    /// for a cell that changes bold, italic, underline, strikethrough and its 24-bit
    /// foreground, background and underline colors; this rounds that up.
    public static let maximumEncodedBytesPerCell = 64
    /// The most bytes one cell takes in plain `capture-pane -J` text, which has no escape
    /// sequences: a UTF-8 character with a few combining marks.
    public static let plainTextBytesPerCell = 16
    /// The most rows in one chunk, however narrow the pane.
    public static let maximumChunkRows = 2_000
    /// The most chunks one load reads. All of them go to tmux in one command queue, and the
    /// control client refuses a write that would leave more than 256 KiB pending on tmux's
    /// stdin. A chunk's command is under 64 bytes, so this keeps the queue to half of that.
    /// On a pane so wide that this binds before ``maximumRows``, the load reads the newest
    /// rows that fit and ``isTruncated`` says so.
    public static let maximumChunks = 2_048

    /// The most rows the sample capture reads.
    public static let maximumSampleRows = 500
    /// The most bytes the sample capture can take, judged by ``maximumEncodedBytesPerCell``.
    public static let maximumSampleBytes = 1_024 * 1_024

    /// Ranges oldest first, ending at row `-1`.
    public let chunks: [Chunk]
    /// History rows the chunks cover when the plan is made.
    public let historyRows: Int
    /// Whether the plan reads less history than tmux holds: tmux holds more than
    /// ``maximumRows``, more than the byte budget is expected to hold, or more than a very
    /// wide pane fits in ``maximumChunks``.
    public let isTruncated: Bool
    /// Rows the oldest chunk reads above the oldest row planned, for rows that scroll into
    /// history before tmux runs it. 0 for a truncated plan, for a pane so wide that a
    /// chunk holds one row, and for a history so close to ``maximumChunks`` that the
    /// extra room would take one chunk more.
    public let growthRows: Int

    /// How many of the newest rows to capture to measure a pane's row size: at most
    /// ``maximumSampleRows``, and few enough that a sample of the densest output stays
    /// within ``maximumSampleBytes``.
    /// - Parameter historySize: The pane's `history_size`.
    /// - Parameter paneWidth: The pane's width in cells.
    /// - Returns: The rows to capture, 0 when the pane has no history.
    public static func sampleRows(historySize: Int, paneWidth: Int) -> Int {
        let densest = max(1, paneWidth) * maximumEncodedBytesPerCell
        return min(max(0, historySize), maximumSampleRows, max(1, maximumSampleBytes / densest))
    }

    /// The bytes one row of `sampledRows` takes on average, counted as the receiver holds a
    /// history row: its bytes and a CR LF.
    /// - Parameter sampledRows: Rows from `capture-pane -p -e`, without line endings.
    /// - Returns: The average rounded up, or nil for an empty sample.
    public static func bytesPerRow(sampledRows: [String]) -> Int? {
        guard !sampledRows.isEmpty else { return nil }
        let bytes = sampledRows.reduce(0) { $0 + $1.utf8.count + 2 }
        return (bytes + sampledRows.count - 1) / sampledRows.count
    }

    /// Cells per chunk for a stream whose command blocks hold at most `bytes`, so that a
    /// chunk of the densest output fills at most half a block.
    /// - Parameter bytes: The largest command block the control stream accepts.
    /// - Parameter bytesPerCell: The most bytes one cell can take in the capture's output.
    /// - Returns: The most cells one chunk may hold, at least 1.
    public static func maximumChunkCells(
        forCommandBlockBytes bytes: Int,
        bytesPerCell: Int = maximumEncodedBytesPerCell
    ) -> Int {
        max(1, bytes / 2 / max(1, bytesPerCell))
    }

    /// Plans the captures for a pane.
    /// - Parameter historySize: The pane's `history_size`.
    /// - Parameter paneWidth: The pane's width in cells. A wide pane gets proportionally
    ///   fewer rows per chunk.
    /// - Parameter maximumCommandBlockBytes: The largest command block the control stream
    ///   accepts before it treats the stream as broken. Every chunk holds at least one row,
    ///   so a pane wider than ``maximumChunkCells(forCommandBlockBytes:)`` gets one-row
    ///   chunks that can exceed the half-block budget.
    /// - Parameter maximumRows: The most history rows to read; defaults to ``maximumRows``.
    /// - Parameter maximumBytes: The most history bytes to ask for, judged by `bytesPerRow`;
    ///   no limit by default.
    /// - Parameter bytesPerRow: The bytes one history row is expected to take, usually
    ///   ``bytesPerRow(sampledRows:)`` of the newest rows.
    /// - Parameter bytesPerCell: The most bytes one cell can take in the capture's output;
    ///   defaults to ``maximumEncodedBytesPerCell`` for `capture-pane -e`. Plain text captures
    ///   pass ``plainTextBytesPerCell``.
    public init(
        historySize: Int,
        paneWidth: Int,
        maximumCommandBlockBytes: Int,
        maximumRows: Int = Self.maximumRows,
        maximumBytes: Int = .max,
        bytesPerRow: Int = 1,
        bytesPerCell: Int = Self.maximumEncodedBytesPerCell
    ) {
        let chunkCells = Self.maximumChunkCells(
            forCommandBlockBytes: maximumCommandBlockBytes, bytesPerCell: bytesPerCell)
        // No row floor: on a very wide pane even a few rows can pass the cell bound.
        let rowsPerChunk = max(1, min(Self.maximumChunkRows, chunkCells / max(1, paneWidth)))
        let available = max(0, historySize)
        let rows = min(
            available,
            max(0, maximumRows),
            Self.maximumChunks * rowsPerChunk,
            max(0, maximumBytes) / max(1, bytesPerRow)
        )
        let truncated = available > rows
        var chunks = truncated ? [] : Self.chunksWithGrowthRoom(rows: rows, rowsPerChunk: rowsPerChunk)
        if chunks.count > Self.maximumChunks { chunks = [] }
        if chunks.isEmpty {
            var top = rows
            while top > 0 {
                let bottom = max(0, top - rowsPerChunk)
                chunks.append(Chunk(start: "-\(top)", end: "-\(bottom + 1)"))
                top = bottom
            }
        }
        self.chunks = chunks
        self.historyRows = rows
        self.isTruncated = truncated
        // The oldest chunk's rows past the ones the plan counts.
        self.growthRows = (chunks.first?.rowCount ?? 0) - (rows - chunks.dropFirst().reduce(0) { $0 + $1.rowCount })
    }

    /// Whether the oldest chunk came back holding every row it asks for, so tmux's history
    /// may now reach past it: more than ``growthRows`` rows scrolled in before tmux ran it.
    /// A plan with no growth room can't tell late rows from planned ones, so any full reply
    /// counts.
    /// - Parameter returnedRows: The rows tmux answered the oldest chunk with.
    /// - Returns: false for a truncated plan, whose ``isTruncated`` already says older rows
    ///   went unread.
    public func oldestChunkMayHaveMissedRows(returnedRows: Int) -> Bool {
        guard !isTruncated, let oldest = chunks.first else { return false }
        return returnedRows >= oldest.rowCount
    }

    /// Whether tmux's history reaches past the oldest chunk's first row, so rows older
    /// than it went unread: more than ``growthRows`` rows scrolled in before tmux ran it.
    /// Use this when the reply's line count is not its row count, as with
    /// `capture-pane -J`, and pass the history size read right after the oldest chunk.
    /// - Parameter historySize: The pane's `history_size` once the oldest chunk was read.
    /// - Returns: false for a truncated plan, whose ``isTruncated`` already says older rows
    ///   went unread.
    public func oldestChunkMayHaveMissedRows(historySize: Int) -> Bool {
        guard !isTruncated, let oldest = chunks.first, let top = Int(oldest.start) else { return false }
        return historySize > -top
    }

    /// Chunks for a whole history whose oldest chunk plans at most half a chunk of rows
    /// and starts a full chunk above its end. tmux starts a range that reaches past its
    /// history at the oldest row, so the extra rows cost nothing when history did not grow.
    private static func chunksWithGrowthRoom(rows: Int, rowsPerChunk: Int) -> [Chunk] {
        guard rows > 0 else { return [] }
        let oldestRows = (rows - 1) % max(1, rowsPerChunk / 2) + 1
        var top = rows - oldestRows
        var chunks = [Chunk(start: "-\(top + rowsPerChunk)", end: "-\(top + 1)")]
        while top > 0 {
            let bottom = max(0, top - rowsPerChunk)
            chunks.append(Chunk(start: "-\(top)", end: "-\(bottom + 1)"))
            top = bottom
        }
        return chunks
    }
}
