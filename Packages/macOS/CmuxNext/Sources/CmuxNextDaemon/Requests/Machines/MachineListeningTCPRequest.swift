import Foundation

/// `MachineListeningTCPRequest` is generated (swift_app/bindings.json, Session family).
extension MachineListeningTCPRequest {
    public struct Response: Decodable, Sendable { public var stdout: String }

    /// Distinct listening ports, ascending, from `ss`/`netstat` lines.
    public static func ports(in table: String) -> [Int] {
        var ports = Set<Int>()
        for line in table.split(whereSeparator: \.isNewline) {
            for field in line.split(separator: " ") where field.contains(":") {
                guard let last = field.split(separator: ":").last, let port = Int(last), port > 0 else { continue }
                ports.insert(port)
                break
            }
        }
        return ports.sorted()
    }
}
