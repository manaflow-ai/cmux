import Foundation
import XCTest

/// What one run of the harness does, written by the host script before `xcodebuild test` starts:
/// `~/ios-v2/verify/run/config-<simulator UDID>.json` on the Mac that hosts the simulator.
struct RunConfig: Decodable {
    /// "ref" = the current app, "new" = the rebuilt app.
    var side: String
    /// Bundle identifier of the app this simulator walks.
    var bundle: String
    /// Path of that app's .app on the host (for a clean reinstall before each state).
    var appPath: String
    /// The candidate commit of this round (recorded in every artifact, on both sides).
    var sha: String
    /// The commit the walked app was built from (the reference commit on the "ref" side).
    var appCommit: String
    /// Host directory the artifacts go to: `<out>/<STATE>-<appearance>/…`.
    var out: String
    /// Host directory the sidecar watches for requests.
    var rpc: String
    /// State ids to walk; empty = every state.
    var states: [String]
    /// "dark", "light".
    var appearances: [String]
    /// Clip / check ids for the motion, UX and performance tests; empty = all.
    var items: [String]?

    static let hostHome: String = {
        let env = ProcessInfo.processInfo.environment
        if let home = env["SIMULATOR_HOST_HOME"], !home.isEmpty { return home }
        // …/Users/NAME/Library/Developer/CoreSimulator/Devices/UDID/data/…
        let path = NSHomeDirectory()
        if let range = path.range(of: "/Library/Developer/CoreSimulator/") { return String(path[..<range.lowerBound]) }
        return path
    }()

    static let udid: String = {
        let env = ProcessInfo.processInfo.environment
        if let udid = env["SIMULATOR_UDID"], !udid.isEmpty { return udid }
        let parts = NSHomeDirectory().components(separatedBy: "/")
        if let index = parts.firstIndex(of: "Devices"), index + 1 < parts.count { return parts[index + 1] }
        return "unknown"
    }()

    static func load() throws -> RunConfig {
        let path = "\(hostHome)/ios-v2/verify/run/config-\(udid).json"
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(RunConfig.self, from: data)
    }
}

/// A step that could not be done. The message goes into the artifact as the reason a state was
/// not captured; it is never swallowed.
struct StepError: Error, CustomStringConvertible {
    var description: String
    init(_ text: String) { description = text }
}

/// Requests to the host: things only `simctl` can do (reinstall an app, record video, read a
/// process's memory). The test writes a request file; `sidecar.sh` on the host answers it.
enum Host {
    private static var counter = 0

    @discardableResult
    static func call(_ config: RunConfig, _ fields: String..., timeout: TimeInterval = 90) throws -> String {
        try call(config, fields, timeout: timeout)
    }

    @discardableResult
    static func call(_ config: RunConfig, _ fields: [String], timeout: TimeInterval = 90) throws -> String {
        counter += 1
        let name = "\(RunConfig.udid)-\(ProcessInfo.processInfo.processIdentifier)-\(counter)"
        let request = "\(config.rpc)/req-\(name)"
        let answer = "\(config.rpc)/ack-\(name)"
        let body = fields.joined(separator: "\t")
        try body.write(toFile: request + ".tmp", atomically: false, encoding: .utf8)
        try FileManager.default.moveItem(atPath: request + ".tmp", toPath: request)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOfFile: answer, encoding: .utf8) {
                try? FileManager.default.removeItem(atPath: answer)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("ERR") { throw StepError("host \(fields.first ?? ""): \(trimmed)") }
                return trimmed
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw StepError("host did not answer '\(body)' in \(Int(timeout)) s")
    }
}
