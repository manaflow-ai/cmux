import Foundation

/// Leo's chats as his Mac (cosmic-gray) listed them on 2026-12-03 07:32Z, sizes and times only
/// (no ids, titles, paths or contents: RFD 0109 keeps his conversations his). Read with
/// `acpmux ls --json --machine cosmic-gray` (live, `--archived`, `--closed`) and
/// `acpmux --json session info` per chat: `historyBytes`, `lastSeq`, `turnCount`, `updatedAt`.
/// Newest first. 42 chats then; Leo, 2026-12-01: "there may well be hundreds of chats", so
/// ``rows(count:)`` repeats his shape (sizes and the spacing of his recency) out to any count.
enum LeoChatShape {
    struct Row {
        /// Seconds since the chat's last activity.
        let ageSec: Int
        /// The chat's history on the Mac (`historyBytes`).
        let bytes: Int
        let records: Int
        let turns: Int
        let pinned: Bool
        let archived: Bool
    }

    static let observed: [Row] = [
        .init(ageSec: 0, bytes: 1623342057, records: 2057317, turns: 7436, pinned: false, archived: false),
        .init(ageSec: 0, bytes: 9084434338, records: 7770472, turns: 13164, pinned: false, archived: false),
        .init(ageSec: 2, bytes: 2331760876, records: 3074549, turns: 9495, pinned: false, archived: false),
        .init(ageSec: 16, bytes: 81526, records: 83, turns: 1, pinned: false, archived: false),
        .init(ageSec: 58, bytes: 23291869, records: 72646, turns: 7144, pinned: false, archived: false),
        .init(ageSec: 58, bytes: 23291869, records: 72646, turns: 7144, pinned: false, archived: true),
        .init(ageSec: 570, bytes: 480422091, records: 599028, turns: 2535, pinned: false, archived: false),
        .init(ageSec: 1348, bytes: 3686348, records: 1512, turns: 8, pinned: false, archived: false),
        .init(ageSec: 1348, bytes: 3686348, records: 1512, turns: 8, pinned: false, archived: true),
        .init(ageSec: 3238, bytes: 61030061, records: 17274, turns: 36, pinned: false, archived: false),
        .init(ageSec: 5677, bytes: 114304367, records: 151504, turns: 281, pinned: false, archived: false),
        .init(ageSec: 6552, bytes: 544068221, records: 744284, turns: 2813, pinned: false, archived: false),
        .init(ageSec: 7369, bytes: 12638165, records: 4269, turns: 20, pinned: false, archived: false),
        .init(ageSec: 7476, bytes: 4824173, records: 1365, turns: 4, pinned: false, archived: false),
        .init(ageSec: 9006, bytes: 4999048, records: 1444, turns: 14, pinned: false, archived: false),
        .init(ageSec: 9006, bytes: 4999048, records: 1444, turns: 14, pinned: false, archived: true),
        .init(ageSec: 9320, bytes: 7456871, records: 2137, turns: 16, pinned: false, archived: false),
        .init(ageSec: 9320, bytes: 7456871, records: 2137, turns: 16, pinned: false, archived: true),
        .init(ageSec: 9640, bytes: 109362220, records: 159852, turns: 264, pinned: false, archived: false),
        .init(ageSec: 10290, bytes: 280215, records: 302, turns: 1, pinned: false, archived: false),
        .init(ageSec: 10849, bytes: 709994, records: 1094, turns: 1, pinned: false, archived: false),
        .init(ageSec: 13398, bytes: 16932755, records: 4006, turns: 12, pinned: false, archived: false),
        .init(ageSec: 14463, bytes: 12531248, records: 7995, turns: 80, pinned: false, archived: false),
        .init(ageSec: 65403, bytes: 1050898, records: 586, turns: 3, pinned: false, archived: false),
        .init(ageSec: 95945, bytes: 252775, records: 375, turns: 4, pinned: false, archived: false),
        .init(ageSec: 99361, bytes: 161269, records: 251, turns: 2, pinned: false, archived: false),
        .init(ageSec: 113630, bytes: 1838938, records: 122, turns: 0, pinned: false, archived: false),
        .init(ageSec: 113631, bytes: 29976476, records: 4841, turns: 77, pinned: false, archived: false),
        .init(ageSec: 137588, bytes: 248994, records: 148, turns: 1, pinned: false, archived: false),
        .init(ageSec: 166696, bytes: 42247, records: 16, turns: 0, pinned: false, archived: false),
        .init(ageSec: 169725, bytes: 141936, records: 57, turns: 0, pinned: false, archived: false),
        .init(ageSec: 169726, bytes: 181500, records: 78, turns: 0, pinned: false, archived: false),
        .init(ageSec: 169729, bytes: 973036, records: 1901, turns: 0, pinned: false, archived: false),
        .init(ageSec: 169869, bytes: 49723, records: 47, turns: 0, pinned: false, archived: false),
        .init(ageSec: 184612, bytes: 2217770313, records: 899938, turns: 4272, pinned: false, archived: false),
        .init(ageSec: 209081, bytes: 12772374, records: 14309, turns: 45, pinned: false, archived: false),
        .init(ageSec: 209094, bytes: 278181, records: 284, turns: 3, pinned: false, archived: false),
        .init(ageSec: 209095, bytes: 1931881, records: 1378, turns: 11, pinned: false, archived: false),
        .init(ageSec: 209097, bytes: 939270719, records: 789891, turns: 648, pinned: false, archived: false),
        .init(ageSec: 209136, bytes: 373569868, records: 295920, turns: 294, pinned: false, archived: false),
        .init(ageSec: 209145, bytes: 3115881, records: 1476, turns: 12, pinned: false, archived: false),
        .init(ageSec: 209151, bytes: 54787598, records: 23260, turns: 16, pinned: false, archived: false),
    ]

    static var count: Int { observed.count }
    static var pinnedCount: Int { observed.filter(\.pinned).count }

    /// `count` chats in Leo's shape, newest first: his chats, then copies of them, each copy
    /// older than the last by his oldest chat's age.
    static func rows(count: Int) -> [Row] {
        let span = (observed.map(\.ageSec).max() ?? 0) + 1
        return (0..<count).map { index in
            let row = observed[index % observed.count]
            return Row(ageSec: row.ageSec + span * (index / observed.count), bytes: row.bytes, records: row.records,
                       turns: row.turns, pinned: row.pinned, archived: row.archived)
        }
    }
}
