#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import Foundation
#if canImport(os)
import os
#endif

/// Writes what a link's tunnel says about its repair data to this phone's log: one line each
/// time the repair data turns on or off, with what turned it (segments sent again, or datagrams
/// lost on the way in), and one line every 10 s while it stays on, with the repair bytes beside
/// the data bytes.
///
/// Without these lines nothing on the phone says whether repair data is on, and a slow upload
/// (repair data on a link the upload fills) reads like a slow network. The lines stay in the
/// local log: no timeline row, nothing sent off the device. The Rust core decides when a line
/// is due; nothing here runs per packet.
enum LinkRepairLog {
    #if canImport(os)
    static let log = Logger(subsystem: "dev.cmux.mobile", category: "link-repair")
    #endif

    /// Follows `handle`'s tunnel until it is gone or the task is cancelled; nil for a link with
    /// no tunnel (WebRTC).
    static func follow(_ handle: LinkHandle) -> Task<Void, Never>? {
        guard let notes = handle.repairNotes() else { return nil }
        return Task.detached(priority: .utility) {
            while !Task.isCancelled, let note = await notes.next() {
                #if canImport(os)
                log.notice("\(line(note), privacy: .public)")
                #else
                // Linux (RFD 0051 route 2) has no os.Logger: the same line goes to standard error.
                FileHandle.standardError.write(Data((line(note) + "\n").utf8))
                #endif
            }
        }
    }

    /// The line for `note`: the same words and fields the Mac's host logs.
    static func line(_ note: RepairLine) -> String {
        let head: String = note.turned ? "link repair turned" : "link repair still on"
        let turn: String = "on=\(note.on) why=\(note.why) resent=\(note.resent) lost=\(note.lost) gaps=\(note.gaps)"
        let counters: String = "turned_on=\(note.turnedOn) rebuilt=\(note.rebuilt) repair_bytes=\(note.repairBytes) data_bytes=\(note.dataBytes)"
        return "\(head) \(turn) \(counters)"
    }
}
#endif
