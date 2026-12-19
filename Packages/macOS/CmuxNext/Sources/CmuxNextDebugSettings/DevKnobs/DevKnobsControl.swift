#if DEBUG
public import CmuxNextSettings

/// `debug.dev_knobs`: `{"preset": "high-load"}`, `{"set": {"net.offline": true, "daemon.delayMs": null}}`,
/// `{"hud": true}`, `{"reload": true}` (read `dev-knobs.json` again), or `{}` to read. Every change runs
/// before the answer; the first refused one answers `{error}` with the state.
public struct DevKnobsControl {
    public init() {}
    @MainActor
    public static func handle(_ params: [String: JSONValue], knobs: DevKnobsService) -> JSONValue {
        var refusal: String?
        if params["reload"]?.boolValue == true { knobs.reload() }
        if let preset = params["preset"]?.stringValue {
            do { try knobs.preset(preset) } catch { refusal = "no preset named \(preset)" }
        }
        if refusal == nil, let set = params["set"]?.objectValue {
            for key in set.keys.sorted() {
                do { try knobs.set(key: key, value: set[key]) } catch {
                    refusal = "\(key): an unknown knob or a value that does not fit it"
                    break
                }
            }
        }
        if let hud = params["hud"]?.boolValue { knobs.showHUD(hud) }
        guard case .object(var fields) = knobs.controlJSON() else { return knobs.controlJSON() }
        if let refusal { fields["error"] = .string(refusal) }
        return .object(fields)
    }
}
#endif
