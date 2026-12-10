import Foundation

/// How far the read of one Mac's Workspaces list is (``AppStore/macListProgress``).
public struct MacListProgress: Sendable, Equatable {
    /// Rows read so far, and how many there are to read (0: not known yet).
    public var read: Int
    public var total: Int
    /// Only the rows that differ from the list the phone kept are read, not the whole list.
    public var changed: Bool

    public init(read: Int, total: Int, changed: Bool) {
        self.read = read
        self.total = total
        self.changed = changed
    }

    /// The line under "Updating…"; nil while there is nothing to count.
    public var text: String? {
        guard read > 0 || total > 0 else { return nil }
        let read = read.formatted(), total = total.formatted()
        switch (changed, self.total > 0) {
        case (true, true): return String(localized: "\(read) of \(total) changed workspaces")
        case (true, false): return String(localized: "\(read) changed workspaces so far")
        case (false, true): return String(localized: "\(read) of \(total) workspaces")
        case (false, false): return String(localized: "\(read) workspaces so far")
        }
    }

    /// The one to say for a list of several Macs: the first Mac (by id) with something to count.
    public static func shown(_ progress: [String: MacListProgress]) -> MacListProgress? {
        progress.sorted { $0.key < $1.key }.map(\.value).first { $0.text != nil }
    }
}
