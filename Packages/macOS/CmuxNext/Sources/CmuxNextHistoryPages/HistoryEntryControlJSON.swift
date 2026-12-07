public import CmuxNextHistory
public import CmuxNextSettings
import Foundation

extension HistoryEntry {
    /// One row of `history.list` (`cmux history list` and `search`, plans/cmux-next/history.md 5.3).
    public var controlJSON: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id), "kind": .string(kind.rawValue),
            "time": .string(ISO8601DateFormatter().string(from: time)), "title": .string(title),
            "available": .bool(isAvailable),
        ]
        if let detail = detail { object["detail"] = .string(detail) }
        if let machine = machineName { object["machine"] = .string(machine) }
        switch payload {
        case .page(let url, let profile):
            object["url"] = .string(url)
            object["browser_profile"] = .string(profile)
        case .location(let location, let isCurrent):
            object["tab"] = .string(location.key.tab)
            object["workspace"] = .string(location.workspace)
            object["current"] = .bool(isCurrent)
        case .closed(let item):
            object["closed_id"] = .string(item.id)
            if let url = item.url { object["url"] = .string(url) }
            if let cwd = item.cwd { object["cwd"] = .string(cwd) }
        case .agent(let session):
            object["provider"] = .string(session.provider)
            object["session_id"] = .string(session.sessionID)
            object["running"] = .bool(session.endedAt == nil)
            if let cwd = session.cwd { object["cwd"] = .string(cwd) }
            if let command = session.resumeCommand { object["resume_command"] = .string(command) }
        case .command(let command):
            if let text = command.command { object["command"] = .string(text) }
            if let cwd = command.cwd { object["cwd"] = .string(cwd) }
            if let code = command.exitCode { object["exit_code"] = .number(Double(code)) }
        }
        return .object(object)
    }
}
