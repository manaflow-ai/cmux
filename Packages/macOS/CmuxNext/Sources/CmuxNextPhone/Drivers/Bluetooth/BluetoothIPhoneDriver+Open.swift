import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.bluetooth")

extension BluetoothIPhoneDriver {
    /// Opens an app (`target`: a bundle id or its name) or a web page (`url`). First `devicectl device process launch`
    /// over the cable (about a second; its service ships in the developer disk image, so a phone without Developer Mode
    /// refuses it), then the keyboard's way: `cmux-phone-core`'s `bluetooth_hid_launch_plan` (Home, the Search pill,
    /// the name, Return; a page: Safari, Command-L, the URL), each stage one helper write.
    func open(target: String?, url: URL?, on udid: String) async throws {
        if let command = Self.launchCommand(target: target, url: url, udid: udid) {
            let result = try await runner.run(command, stdin: nil, deadline: .seconds(30))
            if result.status == 0 { return }
            logger.info("devicectl launch refused, opening with the keyboard: \(result.stderr, privacy: .public)")
        }
        guard let phone = await lockdown(udid), await connected(to: phone) else {
            throw PhoneError.driverNotReady(kind: .bluetooth, why: .needsSetup(BluetoothStrings.pair))
        }
        let screen = try await screenPoints(udid)
        // The phone's language picks the layout the app's name and Command-A are typed with (Command-A is the U.S. Q key
        // on a French phone).
        var fields: [String: Any] = phone.keyboardFields
        fields["screen"] = [screen.x, screen.y]
        if let target { fields["target"] = target }
        if let url { fields["url"] = url.absoluteString }
        if let mode = pointerMode(udid) { fields["pointer"] = mode }
        let plan: LaunchPlan
        do {
            plan = try PhoneRules.reply(LaunchPlan.self, "bluetooth_hid_launch_plan", fields, what: "opening on the iPhone")
        } catch is PhoneRules.Refusal {
            throw PhoneError.unsupported(mode: .device, what: url == nil ? "launch (bluetooth driver)" : "open_url (bluetooth driver)")
        }
        for stage in plan.stages {
            // The stage's own wait (the Home screen settling, Spotlight's results) rides on its last report, so the
            // helper keeps the timing and this side waits for nothing.
            var steps = stage.steps.map { (report: $0.report, afterMS: $0.afterMS) }
            if !steps.isEmpty { steps[steps.count - 1].afterMS += stage.afterMS }
            try await write(steps, to: phone)
        }
    }

    /// `devicectl device process launch` for `target`, or Safari with `url` (web pages only); nil for neither.
    static func launchCommand(target: String?, url: URL?, udid: String) -> [String]? {
        let base = ["devicectl", "device", "process", "launch", "--device", udid, "--quiet"]
        if let url {
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return base + ["--payload-url", url.absoluteString, "com.apple.mobilesafari"]
        }
        guard let target, target.contains(".") else { return nil }
        return base + [target]
    }

    struct LaunchPlan: Decodable {
        struct Stage: Decodable {
            struct Step: Decodable {
                let report: String
                let afterMS: Int
                enum CodingKeys: String, CodingKey {
                    case report
                    case afterMS = "after_ms"
                }
            }
            let steps: [Step]
            let afterMS: Int
            enum CodingKeys: String, CodingKey {
                case steps
                case afterMS = "after_ms"
            }
        }
        let stages: [Stage]
    }
}
