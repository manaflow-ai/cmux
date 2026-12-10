import Foundation

/// Sizes each `list-workspaces` page after the first to the link it comes over
/// (`list-workspaces-page-bytes-v1`): a page asks for the row bytes the last page's reply came at
/// in ``target``, so pages grow on a fast link (fewer round trips: a 2,500-workspace list is 37
/// pages of 64 KiB, about 15 s over a relay at 300 ms) and stay small on a slow one, where one long
/// reply would hold a terminal's attach behind it.
///
/// The rate is the reply's bytes after inflate over its time from ask to last byte, round trip
/// included (the phone cannot tell them apart), so it reads low on short pages and the pages grow
/// over the read. The daemon keeps a page within 64 KiB and 1 MiB of rows.
actor ListPageSizer {
    /// How long a page should take to come.
    static let target: Duration = .seconds(2)

    private var textBytesPerSecond: Double?

    /// The `page_bytes` for the next page, or nil before any page came.
    func pageBytes() -> Int? {
        guard let textBytesPerSecond else { return nil }
        return Self.pageBytes(textBytesPerSecond: textBytesPerSecond)
    }

    func note(textBytes: Int, took: Duration) {
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        guard textBytes > 0, seconds > 0 else { return }
        textBytesPerSecond = Double(textBytes) / seconds
    }

    nonisolated static func pageBytes(textBytesPerSecond: Double) -> Int {
        let seconds = Double(target.components.seconds)
        return Int(min(textBytesPerSecond * seconds, Double(Int32.max)))
    }

    /// `request` for one `list-workspaces` read: a page after the first (it has `after`) asks for
    /// `page_bytes` when the daemon takes it, and every reply is timed for the next.
    nonisolated static func sizing(
        _ sizer: ListPageSizer?,
        _ request: @escaping @Sendable (Data) async throws -> Data
    ) -> @Sendable (Data) async throws -> Data {
        { json in
            guard let sizer else { return try await request(json) }
            var sent = json
            if let bytes = await sizer.pageBytes(),
               var asked = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
               asked["after"] != nil, asked["since"] == nil {
                asked["page_bytes"] = bytes
                sent = (try? JSONSerialization.data(withJSONObject: asked)) ?? json
            }
            let started = ContinuousClock.now
            let reply = try await request(sent)
            await sizer.note(textBytes: reply.count, took: ContinuousClock.now - started)
            return reply
        }
    }
}
