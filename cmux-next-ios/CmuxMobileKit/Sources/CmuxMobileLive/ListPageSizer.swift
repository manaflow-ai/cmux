import Foundation

/// Sizes the pages of a `list-workspaces` read to the link they come over
/// (`list-workspaces-page-bytes-v1`): each request asks for the row bytes the link carried in
/// ``target`` so far in this read, so pages grow on a fast link (a 2,500-workspace list is 37
/// pages of 64 KiB: fewer, larger pages cost the Mac and the phone less per row and leave fewer
/// replies to wait for) and stay 64 KiB on a slow one, where a long reply holds what comes after it.
///
/// The rate is the reply bytes (after inflate) the read has received over the time since its first
/// sized request, round trips included (the phone cannot tell them apart), so it reads low at the
/// start and pages grow over the read. The daemon keeps a page within 64 KiB and 1 MiB of rows; a
/// page that would be 64 KiB or less is asked as before, with no size.
actor ListPageSizer {
    /// How long one page should take to come at the link's rate.
    static let target: Duration = .milliseconds(500)
    /// The daemon's page without a size, and the most it gives (`LIST_WORKSPACES_PAGE_BYTES`,
    /// `LIST_WORKSPACES_MAX_PAGE_BYTES`).
    static let floorBytes = 64 * 1024
    static let ceilingBytes = 1024 * 1024

    private let now: @Sendable () -> Duration
    private var began: Duration?
    private var received = 0

    /// `elapsed` reads a monotonic time (tests pass their own).
    init(elapsed: (@Sendable () -> Duration)? = nil) {
        let start = ContinuousClock.now
        self.now = elapsed ?? { ContinuousClock.now - start }
    }

    /// The read's first sized request goes out now.
    func begin() {
        if began == nil { began = now() }
    }

    /// A page came: `textBytes` of reply.
    func note(textBytes: Int) {
        received += max(0, textBytes)
    }

    /// The `page_bytes` for the next request, or nil for the daemon's own 64 KiB (nothing
    /// measured yet, or a link that carries no more than that in ``target``).
    func pageBytes() -> Int? {
        guard let began, received > 0 else { return nil }
        let took = now() - began
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        guard seconds > 0 else { return nil }
        return Self.pageBytes(textBytesPerSecond: Double(received) / seconds)
    }

    nonisolated static func pageBytes(textBytesPerSecond: Double) -> Int? {
        let seconds = Double(target.components.seconds) + Double(target.components.attoseconds) / 1e18
        let bytes = textBytesPerSecond * seconds
        guard bytes > Double(floorBytes) else { return nil }
        return Int(min(bytes, Double(ceilingBytes)))
    }

    /// The rows to ask for in a page of `pageBytes`, when `rowsPerPage` fit the daemon's 64 KiB.
    nonisolated static func rows(_ rowsPerPage: Int, pageBytes: Int?) -> Int {
        guard let pageBytes, pageBytes > floorBytes else { return rowsPerPage }
        return max(rowsPerPage, Int(Double(rowsPerPage) * Double(pageBytes) / Double(floorBytes)))
    }
}
