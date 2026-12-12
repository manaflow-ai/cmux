#if DEBUG
import Foundation

/// A trace file that rolls over (DEBUG and Demo builds; `CaretTrace`). Lines go to `<name>.txt` in
/// `directory`. A line that would take that file past `cap` bytes first moves it to `<name>.1.txt`,
/// and each older file one number up, so at most `kept` files stay: the newest lines in
/// `<name>.txt`, the oldest in `<name>.<kept - 1>.txt`. It appends to the file an earlier launch
/// left, so a trace survives the relaunch after the moment it caught.
///
/// An actor, so its writes run off the main thread. A failed write (a full disk) drops the line, as
/// `KeyboardPinTrace` does: `write(_:)` of `FileHandle` raises an Objective-C exception there.
actor RollingTraceFile {
    let directory: URL
    let name: String
    /// The most bytes one file takes before the next line rolls it (a longer line still goes in,
    /// alone in a new file).
    let cap: Int
    /// The files kept, the one written to included.
    let kept: Int
    private var handle: FileHandle?
    private var size = 0

    init(directory: URL, name: String, cap: Int, kept: Int) {
        self.directory = directory
        self.name = name
        self.cap = max(cap, 1)
        self.kept = max(kept, 1)
    }

    /// `<name>.txt` for 0, else `<name>.<index>.txt` (1 is the newest of the older files).
    nonisolated func url(_ index: Int) -> URL {
        directory.appendingPathComponent(index == 0 ? "\(name).txt" : "\(name).\(index).txt")
    }

    /// Appends `line` and a newline, rolling first when it would pass `cap`.
    func append(_ line: String) {
        let data = Data((line + "\n").utf8)
        if handle == nil { open() }
        if size > 0, size + data.count > cap { roll() }
        guard let handle, (try? handle.write(contentsOf: data)) != nil else { return }
        size += data.count
    }

    /// Closes the file; the next `append` opens it again at its end.
    func close() {
        try? handle?.close()
        handle = nil
    }

    private func open() {
        let files = FileManager.default
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        let current = url(0)
        if !files.fileExists(atPath: current.path) { files.createFile(atPath: current.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: current)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func roll() {
        close()
        let files = FileManager.default
        try? files.removeItem(at: url(kept - 1))
        for index in stride(from: kept - 2, through: 0, by: -1) {
            try? files.moveItem(at: url(index), to: url(index + 1))
        }
        open()
    }
}
#endif
