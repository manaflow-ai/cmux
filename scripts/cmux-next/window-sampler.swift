// Prints, about every 16 ms, how many of one app's windows are on screen, per process: a JSON line
// {"t": unix seconds, "pids": {"<pid>": count}} each time the counts change. Only the window list's owner pid and bounds
// are read (no titles, so no screen-recording grant). Used by update-handoff-bench.py.
//   window-sampler <app executable path> <seconds>
import AppKit
import Darwin
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 3, let seconds = Double(arguments[2]) else {
    FileHandle.standardError.write(Data("usage: window-sampler EXECUTABLE SECONDS\n".utf8)); exit(2)
}
let executable = URL(fileURLWithPath: arguments[1]).resolvingSymlinksInPath().path
var paths: [pid_t: Bool] = [:]
func isApp(_ pid: pid_t) -> Bool {
    if let known = paths[pid] { return known }
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    let path = length > 0 ? URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path : ""
    paths[pid] = path == executable
    return path == executable
}
let end = Date().addingTimeInterval(seconds)
var last = ""
while Date() < end {
    var counts: [String: Int] = [:]
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in list {
        guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, isApp(pid),
              (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              ((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
              let bounds = window[kCGWindowBounds as String] as? [String: Any],
              ((bounds["Width"] as? NSNumber)?.doubleValue ?? 0) >= 200, ((bounds["Height"] as? NSNumber)?.doubleValue ?? 0) >= 150 else { continue }
        counts[String(pid), default: 0] += 1
    }
    let key = counts.keys.sorted().map { "\($0)=\(counts[$0]!)" }.joined(separator: ",")
    if key != last {
        last = key
        let line = try! JSONSerialization.data(withJSONObject: ["t": Date().timeIntervalSince1970, "pids": counts], options: [.sortedKeys])
        FileHandle.standardOutput.write(line + Data("\n".utf8))
    }
    usleep(16_000)
}
