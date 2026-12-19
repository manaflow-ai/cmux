import CmuxSettings
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A cmux.json number that does not fit an `Int` must be rejected, not
/// truncated: `1e19` used to read as `Int.max` and `2^64 + 9000` as `9000`.
@Suite("Settings file integer range")
struct SettingsFileIntegerRangeTests {
    /// `1e19` and `1e100` saturated to `Int.max`, which passed the `> 0` check;
    /// `2^64 + 9000` wrapped to a plausible `9000`. A fraction is not a port.
    @Test(arguments: ["1e19", "1e100", "18446744073709560616", "32100.5"])
    func oversizedPortBaseKeepsThePreference(literal: String) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.defaults.set(7000, forKey: AutomationSettings.portBaseKey)
        try fixture.writePrimary("{\"automation\":{\"portBase\":\(literal)}}")

        let store = fixture.makeStore()

        #expect(fixture.defaults.integer(forKey: AutomationSettings.portBaseKey) == 7000)
        #expect(!store.configurationIssues.isEmpty)
    }

    /// The second literal is `2^64 + 10`, which wrapped to `10`.
    @Test(arguments: ["1e19", "18446744073709551626", "42.5"])
    func oversizedPortRangeKeepsThePreference(literal: String) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.defaults.set(25, forKey: AutomationSettings.portRangeKey)
        try fixture.writePrimary("{\"automation\":{\"portRange\":\(literal)}}")

        let store = fixture.makeStore()

        #expect(fixture.defaults.integer(forKey: AutomationSettings.portRangeKey) == 25)
        #expect(!store.configurationIssues.isEmpty)
    }

    /// `2^64 + 3` wrapped to `3`, inside the accepted 1 to 20 line range.
    @Test
    func wrappedTextBoxMaxLinesKeepsThePreference() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.defaults.set(5, forKey: TerminalTextBoxInputSettings.maxLinesKey)
        try fixture.writePrimary(#"{"terminal":{"textBoxMaxLines":18446744073709551619}}"#)

        let store = fixture.makeStore()

        #expect(fixture.defaults.integer(forKey: TerminalTextBoxInputSettings.maxLinesKey) == 5)
        #expect(!store.configurationIssues.isEmpty)
    }

    /// A rejected port base must not take the port range down with it.
    @Test(arguments: ["1e19", "0", "-5", "\"9100\""])
    func invalidPortBaseStillReadsPortRange(portBase: String) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.defaults.set(7000, forKey: AutomationSettings.portBaseKey)
        try fixture.writePrimary("{\"automation\":{\"portBase\":\(portBase),\"portRange\":42}}")

        let store = fixture.makeStore()

        #expect(fixture.defaults.integer(forKey: AutomationSettings.portBaseKey) == 7000)
        #expect(fixture.defaults.integer(forKey: AutomationSettings.portRangeKey) == 42)
        #expect(!store.configurationIssues.isEmpty)
    }

    /// A key code that is present but is not a valid `UInt16` marks a corrupt
    /// binding. `1e19`, a fraction and a string must not import the shortcut from
    /// its key string alone, and `2^64 + 20` must not wrap to the key code of "3".
    @Test(arguments: ["1e19", "18446744073709551636", "70000", "-1", "20.5", "true", "\"20\"", "[20]"])
    func corruptKeyCodeRejectsTheBinding(keyCode: String) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        try fixture.writePrimary(Self.openBrowserBinding(keyCode: keyCode))

        let store = fixture.makeStore()

        #expect(store.override(for: .openBrowser) == nil)
    }

    @Test
    func validAndAbsentKeyCodesStillImportTheBinding() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try fixture.writePrimary(Self.openBrowserBinding(keyCode: "20"))
        let withKeyCode = fixture.makeStore().override(for: .openBrowser)
        #expect(withKeyCode?.key == "3")
        #expect(withKeyCode?.keyCode == 20)

        // An absent key code, written either way, imports from the key string.
        for absent in [nil, "null"] {
            try fixture.writePrimary(Self.openBrowserBinding(keyCode: absent))
            let withoutKeyCode = fixture.makeStore().override(for: .openBrowser)
            #expect(withoutKeyCode?.key == "3")
            #expect(withoutKeyCode?.keyCode == nil)
        }
    }

    private static func openBrowserBinding(keyCode: String?) -> String {
        let keyCodeField = keyCode.map { ",\"keyCode\":\($0)" } ?? ""
        return "{\"shortcuts\":{\"bindings\":{\"openBrowser\":{\"first\":{\"key\":\"3\",\"command\":true\(keyCodeField)}}}}}"
    }

    /// Whole numbers keep importing, including ones written with a fraction part.
    @Test(arguments: ["32100", "32100.0"])
    func wholeNumbersStillImport(literal: String) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        try fixture.writePrimary("{\"automation\":{\"portBase\":\(literal),\"portRange\":42}}")

        let store = fixture.makeStore()

        #expect(fixture.defaults.integer(forKey: AutomationSettings.portBaseKey) == 32100)
        #expect(fixture.defaults.integer(forKey: AutomationSettings.portRangeKey) == 42)
        #expect(store.configurationIssues.isEmpty)
    }

    /// An isolated settings file and defaults suite, so the test never reads or
    /// writes the developer's own cmux.json or preferences.
    private struct Fixture {
        let suiteName = "SettingsFileIntegerRangeTests.\(UUID().uuidString)"
        let directory: URL
        let defaults: UserDefaults

        init() throws {
            defaults = try #require(UserDefaults(testSuiteName: suiteName))
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(suiteName, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func writePrimary(_ contents: String) throws {
            try Data(contents.utf8).write(to: directory.appendingPathComponent("cmux.json"))
        }

        func makeStore() -> CmuxSettingsFileStore {
            CmuxSettingsFileStore(
                primaryPath: directory.appendingPathComponent("cmux.json").path,
                fallbackPath: nil,
                additionalFallbackPaths: [],
                notificationCenter: NotificationCenter(),
                userDefaults: defaults,
                languageSettingsStore: LanguageSettingsStore(defaults: defaults, domainName: suiteName),
                passwordStore: SocketControlPasswordStore(
                    environment: [:],
                    fileURL: directory.appendingPathComponent("socket-password"),
                    loadKeychainPassword: { nil },
                    deleteKeychainPassword: { true }
                ),
                startWatching: false,
                isUserDefaultsKeyForcedByProfile: { _ in false }
            )
        }

        func tearDown() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
