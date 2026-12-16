import CmuxNextBrowserCore
import Foundation
import Testing

/// The Swift copy of the agent URL rule passes the vectors the C++ and Rust copies pass
/// (schemas/agent-url-policy/vectors.json): Chromium's own pages, cmux's reserved pages and local files
/// (file://) are refused to agents; the same text inside a path or another scheme is not.
@Suite struct AgentURLPolicyVectorTests {
    struct Vectors: Decodable {
        struct Case: Decodable {
            var url: String
            var refused: Bool
        }

        var cases: [Case]
    }

    static func vectors() throws -> [Vectors.Case] {
        var root = URL(filePath: #filePath)
        for _ in 0 ..< 6 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appending(path: "schemas/agent-url-policy/vectors.json"))
        return try JSONDecoder().decode(Vectors.self, from: data).cases
    }

    @Test func everyVectorGetsItsAnswer() throws {
        let cases = try Self.vectors()
        #expect(cases.count > 50)
        for vector in cases {
            #expect(AgentURLPolicy.refuses(vector.url) == vector.refused, "\(vector.url.debugDescription)")
        }
    }

    @Test func localFilesAreRefusedButTheWordInAPathIsNot() throws {
        let cases = try Self.vectors()
        #expect(cases.contains { $0.url == "file:///etc/hosts" && $0.refused })
        #expect(AgentURLPolicy.refuses("file:///Users/me/report.html"))
        #expect(AgentURLPolicy.refuses(URL(filePath: "/tmp/page.html")))
        #expect(!AgentURLPolicy.refuses("https://example.com/file:///etc/hosts"))
    }
}
