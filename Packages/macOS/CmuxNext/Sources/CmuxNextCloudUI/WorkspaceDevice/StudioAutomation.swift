import AppKit
import CmuxNextActions
import CmuxNextCompat
package import CmuxNextSettings

package nonisolated enum StudioRefusal: Error {
    case invalidParams(String)
    case unavailable(String)
}

extension StudioDevice {
    package static var isEnabledBuild: Bool {
        let build = BuildIdentity(bundle: .main)
        // The device integration is a development feature, so every cmux-next
        // dev artifact can exercise it. Keeping the production boundary here
        // avoids coupling the sidebar to one dogfood tag and prevents a newly
        // named dev build from silently losing its Cloud machine.
        return build.kind == .dev
    }

    package var statusForCLI: JSONValue {
        let state: String = switch link {
        case .missing, .recovery, .unpaired: "unavailable"
        default: scope.isEmpty ? "starting" : "ready"
        }
        return .object(["state": .string(state), "detail": .string(detail), "online": .bool(online)])
    }

    /// Socket requests opt into focus. A result describes the new local
    /// workspace. It never asserts remote shell readiness or message delivery.
    package func openFromCLI(_ params: [String: JSONValue]) throws(StudioRefusal) -> JSONValue {
        let keys: Set<String> = ["mode", "name", "agent", "template", "focus"]
        guard Set(params.keys).isSubset(of: keys),
              let raw = params["mode"]?.stringValue, let mode = StudioMode(rawValue: raw),
              params["focus"] == nil || params["focus"]?.boolValue != nil else {
            throw StudioRefusal.invalidParams("Choose terminal, chat or both.")
        }
        func string(_ key: String) throws(StudioRefusal) -> String? {
            guard let value = params[key] else { return nil }
            guard let text = value.stringValue, !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw StudioRefusal.invalidParams("Invalid \(key).")
            }
            return text
        }
        let name = try string("name") ?? ""
        let template = try string("template")
        let agentName = try string("agent")
        let agent = agentName.flatMap(StudioAgent.init(rawValue:))
        guard name.count <= 60, StudioCreation.validTemplate(template ?? ""),
              agentName == nil || (mode != .terminal && agent != nil) else {
            throw StudioRefusal.invalidParams("Check the workspace name, template and agent.")
        }
        let focus = params["focus"]?.boolValue == true
        let target = host?.deviceWindow(nil)
        guard !scope.isEmpty, bridgeAlive, link != .recovery, link != .unpaired, link != .missing else {
            throw StudioRefusal.unavailable("Open Cloud in cmux and check the connection.")
        }
        if target?.incognito == true {
            throw StudioRefusal.unavailable("Open a regular window to use your cloud pool.")
        }
        let result = ActionRunScope.carrying(ActionRunScope(origin: .cli, allowsViewChange: focus)) {
            create(in: target?.id, mode: mode, focus: focus, name: name, agent: agent, template: template)
        }
        guard let item = result else { throw StudioRefusal.unavailable("Cloud workspace unavailable.") }
        return .object([
            "workspace_id": .string(item), "machine_id": .string(machineID),
            "mode": .string(mode.rawValue), "online": .bool(online),
            "tab_ids": .array(tabIDs(in: item).map(JSONValue.string))
        ])
    }
}
