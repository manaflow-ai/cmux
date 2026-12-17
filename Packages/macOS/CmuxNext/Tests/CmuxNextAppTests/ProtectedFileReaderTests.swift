@testable import CmuxNextBrowserImport
import Foundation
import Testing

/// Safari's files macOS guards with Full Disk Access go through the helper when cmux itself is
/// refused, so a grant to the helper reaches the import with cmux still running (no "Quit &
/// Reopen" of cmux). The helper's own rules are cmux-rd-host's `protected_files` tests.
@Suite(.serialized) struct ProtectedFileReaderTests {
    /// Every helper call, and the answer each gets.
    private final class FakeHelper: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        let answer: @Sendable ([String]) -> ProtectedFileReader.HelperAnswer

        init(answer: @escaping @Sendable ([String]) -> ProtectedFileReader.HelperAnswer) { self.answer = answer }

        func ask(_ arguments: [String]) -> ProtectedFileReader.HelperAnswer {
            lock.withLock { calls.append(arguments) }
            return answer(arguments)
        }

        var asked: [[String]] { lock.withLock { calls } }
    }

    /// The chunks the daemon was sent.
    private final class Uploads: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data] = []
        func add(_ chunk: Data) { lock.withLock { chunks.append(chunk) } }
        var all: [Data] { lock.withLock { chunks } }
    }

    private static func reader(_ helper: FakeHelper, home: URL) -> ProtectedFileReader {
        ProtectedFileReader(holder: URL(fileURLWithPath: "/Applications/cmux.app/Contents/Library/cmux Helper.app"), home: home) { helper.ask($0) }
    }

    /// A home whose Safari folder holds `files`, each unreadable to this process (as macOS refuses
    /// a cmux with no Full Disk Access).
    private static func home(refusing files: [String]) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: "fda-\(UUID().uuidString)", directoryHint: .isDirectory)
        for file in files {
            let url = home.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("in-process".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        }
        return home
    }

    private static func cleanUp(_ home: URL) {
        if let names = FileManager.default.enumerator(atPath: home.path) {
            for case let name as String in names {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.appending(path: name).path)
            }
        }
        try? FileManager.default.removeItem(at: home)
    }

    @Test func theHelperReadsOnlySafarisOwnFiles() {
        let home = URL(fileURLWithPath: "/Users/me")
        for file in ["Library/Safari/Bookmarks.plist", "Library/Safari/History.db", "Library/Safari/History.db-wal",
                     "library/safari/history.db", "Library/SafariTechnologyPreview/History.db",
                     "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"] {
            #expect(ProtectedFileReader.helperReads(home.appending(path: file), home: home), "\(file)")
        }
        for file in ["Library/Safari/LastSession.plist", "Library/Mail/V10/MailData/Envelope Index",
                     "Library/Containers/com.other/Data/Library/Cookies/Cookies.binarycookies"] {
            #expect(!ProtectedFileReader.helperReads(home.appending(path: file), home: home), "\(file)")
        }
        #expect(!ProtectedFileReader.helperReads(URL(fileURLWithPath: "/Users/other/Library/Safari/History.db"), home: home))
    }

    @Test func theHelpersExitStatusIsTheRead() {
        #expect(ProtectedFileReader.read(.init(status: 0, output: Data("bytes".utf8))) == .data(Data("bytes".utf8)))
        #expect(ProtectedFileReader.read(.init(status: 10, output: Data())) == .missing)
        #expect(ProtectedFileReader.read(.init(status: 11, output: Data())) == .denied)
        #expect(ProtectedFileReader.read(.init(status: 3, output: Data("x".utf8))) == .denied, "a refused parent reads nothing")
    }

    /// The regression: Safari reads as blocked until cmux restarts. A file this process may not open
    /// is read by the helper; one it may open never starts the helper.
    @Test func aFileRefusedHereIsReadByTheHelper() async throws {
        let home = try Self.home(refusing: ["Library/Safari/History.db"])
        defer { Self.cleanUp(home) }
        let readable = home.appending(path: "Library/Safari/Bookmarks.plist")
        try Data("here".utf8).write(to: readable)
        let helper = FakeHelper { _ in .init(status: 0, output: Data("from the helper".utf8)) }
        let reader = Self.reader(helper, home: home)
        #expect(await reader.read(readable) == .data(Data("here".utf8)))
        #expect(helper.asked.isEmpty, "a file this process opens never starts the helper")
        let history = home.appending(path: "Library/Safari/History.db")
        #expect(await reader.read(history) == .data(Data("from the helper".utf8)))
        #expect(helper.asked == [["read", history.path]])
        // A file outside Safari's list is never handed to the helper.
        let mail = try Self.home(refusing: ["Library/Mail/Envelope Index"])
        defer { Self.cleanUp(mail) }
        #expect(await Self.reader(helper, home: mail).read(mail.appending(path: "Library/Mail/Envelope Index")) == .denied)
        #expect(helper.asked.count == 1)
    }

    /// The probe asks the helper once, for the refused files only, and takes its answers.
    @Test func theProbeAsksTheHelperForRefusedFilesOnly() async throws {
        let home = try Self.home(refusing: ["Library/Safari/History.db"])
        defer { Self.cleanUp(home) }
        let history = home.appending(path: "Library/Safari/History.db")
        let missing = home.appending(path: "Library/Safari/Bookmarks.plist")
        let line = #"{"files":[{"path":"\#(history.path)","access":"readable"}]}"# + "\n"
        let helper = FakeHelper { _ in .init(status: 0, output: Data(line.utf8)) }
        #expect(await Self.reader(helper, home: home).probe([history, missing]) == [history: .readable, missing: .missing])
        #expect(helper.asked == [["probe", history.path]])
    }

    /// Safari's history reaches the daemon's upload as the helper read it, with cmux refused.
    @Test func safarisHistoryIsUploadedFromTheHelper() async throws {
        let home = try Self.home(refusing: ["Library/Safari/History.db"])
        defer { Self.cleanUp(home) }
        let helper = FakeHelper { _ in .init(status: 0, output: Data("sqlite bytes".utf8)) }
        let uploads = Uploads()
        let reader = BrowserDataReader(protected: ProtectedProfileUpload(home: home, reader: Self.reader(helper, home: home))) { request in
            let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any] ?? [:]
            if fields["reader"] as? String == "upload.append", let chunk = (fields["base64"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                uploads.add(chunk)
            }
            let reply: [String: Any] = fields["reader"] as? String == "safari.history" ? ["ok": [Any]()] : ["ok": NSNull()]
            return try JSONSerialization.data(withJSONObject: reply)
        }
        _ = try await reader.history(.safari, file: home.appending(path: "Library/Safari/History.db"), limit: 10)
        #expect(uploads.all == [Data("sqlite bytes".utf8)])
        #expect(helper.asked == [["read", home.appending(path: "Library/Safari/History.db").path]])
    }

    @Test func withNoHelperARefusedFileStaysRefused() async throws {
        let home = try Self.home(refusing: ["Library/Safari/History.db"])
        defer { Self.cleanUp(home) }
        let history = home.appending(path: "Library/Safari/History.db")
        #expect(await ProtectedFileReader.inProcess.read(history) == .denied)
        #expect(await ProtectedFileReader.inProcess.read(home.appending(path: "Library/Safari/None.db")) == .missing)
        #expect(await ProtectedFileReader.inProcess.probe([history]) == [history: .denied])
    }

    /// Detection takes the helper's answer for Safari's files: Safari's row offers its data
    /// instead of "Needs Full Disk Access" once the helper has the grant.
    @Test func detectionShowsSafariReadableThroughTheHelper() throws {
        let home = try Self.home(refusing: ["Library/Safari/Bookmarks.plist", "Library/Safari/History.db"])
        defer { Self.cleanUp(home) }
        var environment = ImportEnvironment(homeDirectory: home, locateApp: { _ in nil }, readsOtherAppContainers: true)
        let blocked = try #require(BrowserSourceDetector(environment: environment).detect(.safari))
        #expect(blocked.needsFullDiskAccess)
        for file in ["Bookmarks.plist", "History.db"] {
            environment.protectedAccess[home.appending(path: "Library/Safari/\(file)").path] = .readable
        }
        let granted = try #require(BrowserSourceDetector(environment: environment).detect(.safari))
        #expect(!granted.needsFullDiskAccess)
        #expect(granted.profiles.first?.availability[.bookmarks] == .available)
        #expect(granted.profiles.first?.availability[.history] == .available)
    }

    /// Safari's cookies come from the bytes the reader gave; a refusal still says Full Disk Access.
    @Test func safariCookiesUseThePreReadBytes() throws {
        let profile = BrowserSourceProfile(browser: .safari, directoryName: "Safari", displayName: "Safari",
                                           path: URL(fileURLWithPath: "/Users/me/Library/Safari"), availability: [:])
        #expect(CookieImporter.safariCookieFile(profile)?.path
            == "/Users/me/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies")
        #expect(throws: CookieImportError.needsFullDiskAccess) {
            try CookieImporter.read(profile, keys: FixedKeys(), now: Date(), safariCookies: .denied)
        }
        #expect(try CookieImporter.read(profile, keys: FixedKeys(), now: Date(), safariCookies: .missing).cookies.isEmpty)
    }

    private struct FixedKeys: SafeStorageKeyProviding {
        func password(service: String) throws(CookieImportError) -> SecretBytes { throw .refused }
        func password(service: String, account: String?) throws(CookieImportError) -> SecretBytes { throw .refused }
    }
}
