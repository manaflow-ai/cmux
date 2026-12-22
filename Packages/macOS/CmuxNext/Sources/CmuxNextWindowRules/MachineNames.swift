import Foundation

/// A machine name over several kinds of machine (an SSH machine and a paired server can be one computer, one name).
public nonisolated struct MachineNames {
    public nonisolated init() {}
    /// The ids `target` means, one per kind at most, in `kinds` order: each kind's machine by id, else by one unique name
    /// (``WindowRules/machine(target:machines:active:)``; a name two machines of one kind share means none of that
    /// kind). A `KIND:` prefix (`ssh:devdesk`) asks that kind only. Names compare as ``normalized(_:)`` leaves them.
    public static func ids(_ target: String, kinds: KeyValuePairs<String, [WindowRules.Machine]>, rules: WindowRules = WindowRules()) -> [String] {
        var name = normalized(target), asked = kinds.map(\.key)
        if let kind = asked.first(where: { name.lowercased().hasPrefix($0 + ":") }) {
            name = normalized(String(name.dropFirst(kind.count + 1)))
            asked = [kind]
        }
        guard !name.isEmpty else { return [] }
        return kinds.compactMap { kind, machines in
            guard asked.contains(kind), !machines.isEmpty,
                  case .success(let index)? = rules.machine(target: name, machines: machines, active: nil), machines.indices.contains(index) else { return nil }
            return machines[index].id
        }
    }

    /// `name` without surrounding whitespace or a trailing dot (a fully qualified host name).
    public static func normalized(_ name: String) -> String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.hasSuffix(".") ? String(value.dropLast()) : value
    }
}
