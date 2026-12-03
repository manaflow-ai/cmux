package import CmuxNextCompat
import Foundation

extension HiddenChatPages {
    /// How many hidden idle chats, the most recently hidden, wait ``idleRelease`` (the class doc's warm set): 6 on
    /// a Mac with 16 GB or more, 4 below, 2 under memory pressure. A constant per Mac: open chats past it give
    /// their page back after ``minimumHidden``, so their number costs nothing.
    ///
    /// It was 2 chats for 60 s. A person going between a handful of chats then met a page built from nothing on
    /// most switches: it lays out, finds its place and pages in rows where they watch (2026-12-01, a chat that
    /// blinks and blanks now and then: of 670 chat loads in that Mac's flicker ring, 416 moved after they
    /// showed and 98 drew a frame with no row). Memory pressure brings back the old size and wait.
    package static func warmHidden(physicalBytes: UInt64, pressure: MemoryPressureLevel) -> Int {
        guard pressure == .normal else { return 2 }
        return physicalBytes >= 16 << 30 ? 6 : 4
    }

    /// This Mac's physical memory.
    package static var thisMacMemory: UInt64 { ProcessInfo.processInfo.physicalMemory }
}
