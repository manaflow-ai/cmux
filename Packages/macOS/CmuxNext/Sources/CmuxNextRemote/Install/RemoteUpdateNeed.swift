public import Foundation

/// The answer of the app's bundled `cmux-tui remote update-need` (cx-3r9mt): whether a machine's
/// cmux-tui is older, the same or newer. The rule lives in cmux-tui (`cmux_remote::update_need`);
/// the app only reads `need` and `reason`.
public struct RemoteUpdateNeed: Sendable, Equatable {
    /// `older`, `none` or `newer`.
    public let need: String
    public let reason: String

    /// The machine lacks a capability the app's own cmux-tui serves (`older` by `capabilities`), not
    /// only an older build time.
    public var lacksOwnCapabilities: Bool { need == "older" && reason == "capabilities" }
}

extension RemoteInstallPlan {
    /// Why this plan must not run on the machine `probe` describes, or nil. It refuses only a no-op that
    /// hides a wrong build: the machine already runs this plan's build while the update rule (`need`)
    /// says that build lacks capabilities the app's own cmux-tui (`own` commit) serves. The plan then
    /// resolved to a published build that is not the app's own (the app's cmux-tui is not published, or
    /// its build stamp names another source), and reinstalling it would leave the machine as it is.
    /// A tree build published by an earlier commit serves the same capabilities, so it is never refused.
    public func refusal(on probe: RemoteProbe, need: RemoteUpdateNeed, own: String) -> RemoteInstallError? {
        guard need.lacksOwnCapabilities, probe.buildIdentity?.lowercased() == commit else { return nil }
        return .publishedBuildBehind(own: own.lowercased(), published: commit)
    }
}

extension RemoteProbe {
    /// Asks `binary` about the machine whose `remote-probe --json` is this probe; nil when the
    /// binary cannot answer (an app whose cmux-tui predates the command), so nothing is installed.
    public func updateNeed(asking binary: URL) async -> RemoteUpdateNeed? {
        guard let result = try? await SSHProcessRunner.run([binary.path, "remote", "update-need", "--probe-json", "-"],
                                                           input: .data(Data(json.utf8)),
                                                           environment: ProcessInfo.processInfo.environment,
                                                           deadline: .seconds(10), label: "cmux-tui remote update-need"),
              result.status == 0,
              let object = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [String: Any],
              let need = object["need"] as? String, let reason = object["reason"] as? String else { return nil }
        return RemoteUpdateNeed(need: need, reason: reason)
    }
}
