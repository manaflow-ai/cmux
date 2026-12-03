import CmuxNextCloud
import Foundation

extension CloudMachineRoute {
    /// The machine-side facts a failed start keeps before it deletes the machine it made (``facts()``): the image it
    /// booted (`/etc/cmux/image-stamp`, `bake-instance-id`), its cmux-tui's version, then the model-route report
    /// (``report()``'s command). Production 2026-11-29 13:31Z (cmuxterm-hq run 46263726369): a new machine refused for
    /// "Claude's model route isn't available" was deleted before anything read it, so the probe row had no image and no
    /// route report and the cause could not be told. Names, stamps and verdicts only, never a key.
    public nonisolated static func factsCommand(route: String) -> String {
        "for f in image-stamp bake-instance-id; do printf '%s=' \"$f\"; head -c 200 \"/etc/cmux/$f\" 2>/dev/null | tr -d '\\n'; echo; done; "
            + "c=/home/cmux/.cmux/bin/cmux-tui; [ -x \"$c\" ] || c=cmux-tui; printf 'cmux-tui-version='; \"$c\" --version 2>/dev/null | head -n 1 | head -c 120; echo; "
            + route
    }

    /// The bound of ``facts()``'s read: it runs before a failed start's delete, so a machine that does not answer
    /// never holds that delete past it.
    public static let factsWithin: Duration = .seconds(20)

    /// The machine's facts for a failed start's error, read before its delete: `machine_image_stamp`,
    /// `machine_bake_instance_id`, `machine_cmux_tui_version` and `machine_route_report` (the report's JSON line, as
    /// `cmux cloud machine-auth` prints it). What could not be read is left out, and `machine_facts_unread` says why;
    /// never throws, never starts the machine, and gives up at ``factsWithin``.
    public func facts() async -> [String: String] {
        guard let route = CloudStartCore().call("cloud_machine_route", Request(stdout: nil), as: Reply.self)?.command else {
            return ["machine_facts_unread": "no route command"]
        }
        let plain = self.plain, command = Self.factsCommand(route: route), within = Self.factsWithin
        let read: [String: String]? = await CloudOutdatedMachine.bounded(within, clock: ContinuousClock()) {
            do { return Self.facts(in: try await plain(command, Int(within.components.seconds) * 1000).stdout) } catch {
                return ["machine_facts_unread": String(String(describing: error).prefix(300))]
            }
        }
        return read ?? ["machine_facts_unread": "no answer within \(within.components.seconds) s"]
    }

    /// ``facts()``'s fields in the output of ``factsCommand(route:)``.
    public nonisolated static func facts(in stdout: String) -> [String: String] {
        var out: [String: String] = [:]
        let keys = ["image-stamp": "machine_image_stamp", "bake-instance-id": "machine_bake_instance_id", "cmux-tui-version": "machine_cmux_tui_version"]
        for line in stdout.split(whereSeparator: \.isNewline) {
            let (key, value) = (line.prefix { $0 != "=" }, line.drop { $0 != "=" }.dropFirst())
            if let name = keys[String(key)], !value.trimmingCharacters(in: .whitespaces).isEmpty { out[name] = String(value.prefix(200)) }
        }
        if let report = stdout.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("{") && $0.contains("\"agents\"") }) {
            out["machine_route_report"] = String(report.prefix(4000))
        } else {
            out["machine_facts_unread"] = "no model-route report (the machine's cmux-tui predates it, or did not answer)"
        }
        return out
    }
}
