import CmuxNextActions
@testable import CmuxNextImportCards
@testable import CmuxNextImportSuggestions
import CmuxNextTestSupport
import Foundation
import Testing

/// Settings › Import's "Other cmux Installs" rows come from the bundled `cmux import`: a read whose
/// `cmux` did not resolve is not kept as fresh (a dev build once listed no installs for ten minutes
/// after such a read), and a listing asked for before the cards had a host is read when they start.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct ImportSuggestionsCenterInstallsTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Counts the host's `cli()` calls and answers with `url` (nil: no bundled `cmux`).
    @MainActor final class CLI {
        var url: URL?
        private(set) var asked = 0
        init(_ url: URL?) { self.url = url }
        func resolve() -> URL? {
            asked += 1
            return url
        }
    }

    private static func center() throws -> ImportSuggestionsCenter {
        let defaults = try #require(UserDefaults(testSuiteName: "import-installs-\(UUID().uuidString)"))
        let ledger = FileManager.default.temporaryDirectory.appending(path: "import-jobs-\(UUID().uuidString).json")
        let center = ImportSuggestionsCenter(defaults: defaults, ledgerURL: ledger, now: { Self.now })
        center.scanThisMac = { _ in [] }
        return center
    }

    private static func host(_ cli: CLI) -> ImportCardsHost {
        ImportCardsHost(runImport: { _, _, _ in throw CancellationError() }, importedProfiles: { [] },
                        openSettings: { _ in }, importClassic: { _ in nil }, classicAvailability: { .unavailable },
                        cli: { await cli.resolve() })
    }

    /// A `cmux` that answers `import --json` with one DEV install and its dry run with 2 to add, 1 differing.
    private static func fakeCLI() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "fake-cmux-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "cmux")
        try """
        #!/bin/sh
        case "$*" in
          "import --json") echo '{"installs":[{"key":"com.example.dev","name":"cmux DEV example","bundle_id":"com.example.dev"}]}' ;;
          "import --from com.example.dev --json") echo '{"plan":{"summary":[{"add":2,"differs":1,"steps":0}]}}' ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test func aReadWithNoCLIIsNotKeptAsFresh() async throws {
        let center = try Self.center()
        let cli = CLI(nil)
        center.host = Self.host(cli)
        center.readInstallsIfStale()
        await center.installRead?.value
        #expect(cli.asked == 1 && center.installsReadAt == nil)
        // The next listing asks again, and this time `cmux` answers.
        cli.url = try Self.fakeCLI()
        center.readInstallsIfStale()
        await center.installRead?.value
        #expect(cli.asked == 2)
        let install = try #require(center.installs.first)
        #expect(center.installs.count == 1 && install.kind == .cmuxInstall && install.name == "cmux DEV example")
        #expect(install.install?.add == 2 && install.install?.differs == 1)
        #expect(center.installsReadAt == Self.now)
        // Fresh now: a listing within the rescan interval reads nothing.
        center.readInstallsIfStale()
        #expect(center.installRead == nil && cli.asked == 2)
    }

    @Test func aListingBeforeTheHostIsReadWhenTheCardsStart() async throws {
        let center = try Self.center()
        center.readInstallsIfStale()
        #expect(center.installRead == nil && center.installsWanted)
        let cli = CLI(try Self.fakeCLI())
        center.start(host: Self.host(cli), registry: ActionRegistry())
        await center.installRead?.value
        #expect(cli.asked == 1 && center.installs.count == 1 && !center.installsWanted)
    }
}
