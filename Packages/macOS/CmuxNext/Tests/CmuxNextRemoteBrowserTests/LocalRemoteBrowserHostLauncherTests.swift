@testable import CmuxNextRemoteBrowser
import Foundation
import Testing

struct LocalRemoteBrowserHostLauncherTests {
    @Test func makeSecretProducesUnique64LowercaseHexCharacters() {
        let first = LocalRemoteBrowserHost.makeSecret()
        let second = LocalRemoteBrowserHost.makeSecret()
        #expect(first != nil && second != nil)
        guard let first, let second else { return }
        #expect(first.count == 64 && second.count == 64)
        #expect(first != second)
        let allowed = Set("0123456789abcdef")
        #expect(first.allSatisfy(allowed.contains))
        #expect(second.allSatisfy(allowed.contains))
    }

    @Test func readListeningLineParsesMultiLineAndSplitChunks() async {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        continuation.yield(Data("booting host\nlog line\n{\"listen".utf8))
        continuation.yield(Data("ing\":\"127.0.0.1:43210\"}\nextra\n".utf8))
        continuation.finish()

        let launcher = LocalRemoteBrowserHostLauncher(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], environment: [:])
        let listening = await launcher.readListeningLine(from: stream)
        #expect(listening?.endpoint.port == 43210)
    }
}
