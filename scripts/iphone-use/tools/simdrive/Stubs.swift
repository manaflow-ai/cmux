import Foundation
// Stand-ins for the app types the CmuxNextPhone simulator files name, so they build alone (build-helpers.sh).
public struct PhonePoint: Sendable, Hashable, Codable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public enum PhoneMode: String, Sendable, Hashable, Codable { case simulator = "sim", device = "dev" }
public enum PhoneTool: String, Sendable, Hashable, Codable { case xcode }
public enum PhoneError: Error, Sendable, Hashable, CustomStringConvertible {
    case unknownDevice(String)
    case unsupported(mode: PhoneMode, what: String)
    case notRunning(String)
    case missingTool(PhoneTool)
    case outsideScreen
    case unreadable(what: String)
    case timedOut(what: String)
    public var description: String { "\(self)" }
}
extension FileManager { static var checked: FileManager { .default } }
