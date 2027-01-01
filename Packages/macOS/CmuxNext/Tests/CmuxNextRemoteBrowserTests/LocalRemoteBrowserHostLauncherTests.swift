import CmuxNextRemoteView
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

    @Test func listeningLineMatchesReferenceJSONSerializationParity() {
        let lines: [String] = [
            "{\"listening\":\"127.0.0.1:4103\"}",
            "  { \"listening\" : \"127.0.0.1:04103\" , \"extra\" : \"ok\" } \n",
            "{\"listening\":\"127.0.0.1:1024\"}",
            "{\"listening\":\"127.0.0.1:65535\"}",
            "{\"listening\":\"127.0.0.1:80\"}",
            "{\"listening\":\"127.0.0.1:0\"}",
            "{\"listening\":\"127.0.0.1:65536\"}",
            "{\"listening\":\"0.0.0.0:4103\"}",
            "{\"listening\":\"localhost:4103\"}",
            "{\"listening\":\"127.0.0.1:4103\",\"listening\":\"127.0.0.1:5000\"}",
            "{\"listening\":\"\\u003127.0.0.1:4103\"}",
            "{\"listening\":\"127.0.0.1:4103\"} trailing",
            "{\"listening\":4103}",
            "{}",
            "booting host",
            "",
        ]
        for line in lines {
            let refPort: UInt16? = {
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let addr = obj["listening"] as? String,
                      addr.hasPrefix("127.0.0.1:"),
                      let port = UInt16(addr.dropFirst("127.0.0.1:".count)),
                      let ep = RemoteRdLoopbackEndpoint(port: port) else { return nil }
                return ep.port
            }()
            #expect(RemoteBrowserHostListening(line: line)?.endpoint.port == refPort, "line: \(line)")
        }
    }

    #if DEBUG
    @Test func tabRecordMatchesAddressURLAndRoundTripParity() {
        let urlCases: [String] = [
            "cmux://remote-browser?address=127.0.0.1:4103",
            "CMUX://REMOTE-BROWSER?address=LOCALHOST:4103&url=HTTPS://example.com/a/b&secret_file=/tmp/sec&machine=mac-1",
            "cmux://remote-browser?address=4103&url=https://example.com/?a%3D1%26b%3D2",
            "cmux://remote-browser?address=127.0.0.1:4103&url=javascript:alert(1)",
            "cmux://remote-browser?address&address=127.0.0.1:4103",
            "cmux://remote-browser?address=127.0.0.1:4103&machine=a+b",
            "cmux://remote-browser?address=127.0.0.1:80",
            "cmux://remote-browser?address=example.com:4103",
            "cmux://remote-browser?address=127.0.0.1:99999",
            "cmux://other-host?address=127.0.0.1:4103",
            "https://remote-browser?address=127.0.0.1:4103",
            "cmux://remote-browser",
        ]
        for raw in urlCases {
            guard let url = URL(string: raw) else { continue }
            let refMatches = url.scheme?.lowercased() == RemoteBrowserTabRecord.scheme
                && url.host()?.lowercased() == RemoteBrowserTabRecord.urlHost
            #expect(RemoteBrowserTabRecord.matches(url) == refMatches, "matches: \(raw)")
            let actual = RemoteBrowserTabRecord(url: url)
            let ref: RemoteBrowserTabRecord? = {
                guard refMatches, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let addr = items.first(where: { $0.name == "address" })?.value else { return nil }
                let first = items.first(where: { $0.name == "url" })?.value.flatMap(URL.init(string:))
                let initial = first.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
                let trimmed = addr.trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
                let portText: Substring
                switch parts.count {
                case 1: portText = parts[0]
                case 2 where ["127.0.0.1", "localhost"].contains(parts[0].lowercased()): portText = parts[1]
                default: return nil
                }
                guard let port = UInt16(portText), let ep = RemoteRdLoopbackEndpoint(port: port) else { return nil }
                let sf = items.first(where: { $0.name == "secret_file" })?.value
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
                let path = sf.map { RemoteBrowserSecretFile(path: $0).path }
                if let path, !path.hasPrefix("/") { return nil }
                return RemoteBrowserTabRecord(endpoint: ep, initialURL: initial, secretFile: path,
                                              machine: items.first(where: { $0.name == "machine" })?.value)
            }()
            #expect(actual == ref, "url: \(raw)")
            if let rec = actual {
                var c = URLComponents()
                c.scheme = "cmux"; c.host = "remote-browser"
                c.queryItems = [URLQueryItem(name: "address", value: rec.address)]
                    + (rec.initialURL.map { [URLQueryItem(name: "url", value: $0.absoluteString)] } ?? [])
                    + (rec.secretFile.map { [URLQueryItem(name: "secret_file", value: $0)] } ?? [])
                    + (rec.machine.map { [URLQueryItem(name: "machine", value: $0)] } ?? [])
                #expect(rec.url.absoluteString == c.url?.absoluteString)
            }
        }
        // Unicode NBSP trim parity
        #expect(RemoteBrowserTabRecord(address: "\u{00A0}LOCALHOST:4103\u{00A0}")?.endpoint.port == 4103)
        #expect(RemoteBrowserTabRecord(address: " 127.0.0.1:4103 ", secretFile: "relative/file") == nil)
    }
    #endif
}
