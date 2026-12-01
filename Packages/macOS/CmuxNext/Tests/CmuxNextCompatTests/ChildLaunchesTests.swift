@testable import CmuxNextCompat
import Foundation
import Testing

/// ``ChildLaunches`` keys a child by its executable and its first two words that are not options, so
/// `cmux --socket S cloud api` and `cmux cloud api` are one row (perf-gate.py idle gates that row at 0).
struct ChildLaunchesTests {
    @Test func keySkipsOptionsAndTheirValues() {
        let cmux = URL(fileURLWithPath: "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux")
        #expect(ChildLaunches.key(executable: cmux, arguments: ["cloud", "api"]) == "cmux cloud api")
        #expect(ChildLaunches.key(executable: cmux, arguments: ["--socket", "/tmp/s", "cloud", "api"]) == "cmux cloud api")
        #expect(ChildLaunches.key(executable: cmux, arguments: ["--json=1", "cloud", "hybrid-begin", "id"]) == "cmux cloud hybrid-begin")
        #expect(ChildLaunches.key(executable: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: ["-T", "host"]) == "ssh host")
        #expect(ChildLaunches.key(executable: nil, arguments: []) == "?")
    }

    @Test func countsEachLaunchAndResets() {
        let launches = ChildLaunches()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cmux")
        process.arguments = ["cloud", "api"]
        launches.note(process)
        launches.note(process)
        #expect(launches.snapshot(reset: true) == ["cmux cloud api": 2])
        #expect(launches.snapshot().isEmpty)
    }
}
