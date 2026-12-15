import Foundation
import Testing

/// The App Store distribution configurations ship without the widget extension and without
/// widget push (PROTOCOL.md "Widget push", "Builds"): project.yml and the extension's
/// entitlements must keep it so. Read from the checkout, no build.
struct WidgetPushBuildConfigTests {
    static let distribution = ["TestFlight", "TestFlightStaging", "AppStore", "Beta"]

    /// `cmux-next-ios/`, from this file.
    static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // CmuxMobileWidgetsTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // CmuxMobileKit
        .deletingLastPathComponent() // cmux-next-ios

    static func read(_ path: String) throws -> String {
        try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    static func indent(_ line: Substring) -> Int { line.prefix { $0 == " " }.count }

    /// The lines nested under the first `key:` line at `indent` in `start..<end`, comments and
    /// blank lines dropped, with where the key is and where its block ends; nil when there is none.
    static func block(_ lines: [Substring], key: String, indent: Int, from start: Int = 0, to end: Int? = nil) -> (lines: [Substring], at: Int, end: Int)? {
        let end = end ?? lines.count
        guard let at = (start..<end).first(where: { indent == Self.indent(lines[$0]) && lines[$0].trimmingCharacters(in: .whitespaces) == "\(key):" })
        else { return nil }
        var out: [Substring] = []
        var index = at + 1
        while index < end {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                if Self.indent(line) <= indent { break }
                out.append(line)
            }
            index += 1
        }
        return (out, at, index)
    }

    /// `KEY: value` of a block's own lines (unquoted).
    static func value(_ lines: [Substring], _ key: String) -> String? {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(key + ":") else { continue }
            return trimmed.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\"", with: "")
        }
        return nil
    }

    var lines: [Substring] { get throws { try Self.read("project.yml").split(separator: "\n", omittingEmptySubsequences: false) } }

    @Test func distributionConfigurationsStripTheExtensionAndHaveNoWidgetPush() throws {
        let lines = try lines
        let settings = try #require(Self.block(lines, key: "settings", indent: 0))
        let base = try #require(Self.block(lines, key: "base", indent: 2, from: settings.at, to: settings.end))
        #expect(Self.value(base.lines, "CMUX_MOBILE_WIDGET_PUSH") == "NO", "widget push must be off by default")
        let configs = try #require(Self.block(lines, key: "configs", indent: 2, from: settings.at, to: settings.end))
        for name in Self.distribution {
            let config = try #require(Self.block(lines, key: name, indent: 4, from: configs.at, to: configs.end),
                                      "no \(name) in settings.configs")
            #expect(Self.value(config.lines, "CMUX_MOBILE_WIDGETS") == "NO", "\(name) must strip the widget extension")
            let push = Self.value(config.lines, "CMUX_MOBILE_WIDGET_PUSH")
            #expect(push == nil || push == "NO", "\(name) must not turn widget push on")
        }
    }

    @Test func theWidgetExtensionGainsNoEntitlementInDistribution() throws {
        let lines = try lines
        let targets = try #require(Self.block(lines, key: "targets", indent: 0))
        let target = try #require(Self.block(lines, key: "CmuxMobileWidgetExtension", indent: 2, from: targets.at, to: targets.end))
        let end = target.end
        let settings = try #require(Self.block(lines, key: "settings", indent: 4, from: target.at, to: end))
        let base = try #require(Self.block(lines, key: "base", indent: 6, from: settings.at, to: settings.end))
        #expect(Self.value(base.lines, "CMUX_MOBILE_WIDGET_ENTITLEMENTS_NO") == "Widgets/AgentWidgets.entitlements")
        #expect(Self.value(base.lines, "CODE_SIGN_ENTITLEMENTS") == "$(CMUX_MOBILE_WIDGET_ENTITLEMENTS_$(CMUX_MOBILE_WIDGET_PUSH))")
        let configs = try #require(Self.block(lines, key: "configs", indent: 6, from: settings.at, to: settings.end))
        for name in Self.distribution {
            let config = try #require(Self.block(lines, key: name, indent: 8, from: configs.at, to: configs.end), "no \(name) in the extension's configs")
            #expect(Self.value(config.lines, "CODE_SIGNING_ALLOWED") == "NO", "\(name) must build the extension unsigned")
            for key in ["CODE_SIGN_ENTITLEMENTS", "CMUX_MOBILE_WIDGET_PUSH", "CMUX_MOBILE_WIDGET_ENTITLEMENTS_NO", "CMUX_MOBILE_WIDGETS"] {
                #expect(Self.value(config.lines, key) == nil, "\(name) must not set \(key) on the extension")
            }
        }
        // What every configuration without widget push signs with.
        let plain = try Self.read("Widgets/AgentWidgets.entitlements")
        #expect(!plain.contains("aps-environment"))
        #expect(try Self.read("Widgets/AgentWidgets-Push.entitlements").contains("<string>development</string>"))
    }

    @Test func theAppStillRemovesTheExtensionWhenWidgetsAreOff() throws {
        let project = try Self.read("project.yml")
        #expect(project.contains("[ \"${CMUX_MOBILE_WIDGETS}\" = NO ] || exit 0"))
        #expect(project.contains("rm -rf \"${TARGET_BUILD_DIR}/${PLUGINS_FOLDER_PATH}/CmuxMobileWidgetExtension.appex\""))
    }
}
