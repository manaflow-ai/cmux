import Foundation
import Testing
@testable import CmuxEgress

/// The guard that keeps the two chat panes on one rule for web video (Lawrence, 2026-12-04): Swift's
/// `WebMedia` (the agent pane's host and the Chief pane) must say exactly what
/// `schemas/web-media/policy.json` says; the agent pane's page has the same test against the same file
/// (webviews/test/web-media-policy.test.ts). A change to either side alone fails one of them.
struct WebMediaPolicyTests {
    struct Case: Decodable {
        let src: String
        let kind: String?
        let clickFree: Bool
    }

    struct Policy: Decodable {
        let videoExtensions: [String]
        let audioExtensions: [String]
        let clickFreeSources: [String]
        let rawHops: [String]
        let attachmentHops: [String]
        let autoMaximumBytes: Int
        let autoTimeoutSeconds: Int
        let maximumBytes: Int
        let timeoutSeconds: Int
        let cases: [Case]
        let local: Local
    }

    struct LocalCase: Decodable {
        let src: String
        let plays: Bool
        let denied: Bool
    }

    struct Local: Decodable {
        let videoExtensions: [String]
        let deniedFolders: [String]
        let home: String
        let roots: [String]
        let cases: [LocalCase]
    }

    static func policy() throws -> Policy {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0 ..< 6 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appending(path: "schemas/web-media/policy.json"))
        return try JSONDecoder().decode(Policy.self, from: data)
    }

    @Test func theConstantsAreThePolicyFiles() throws {
        let p = try Self.policy()
        #expect(WebMedia.videoExtensions == p.videoExtensions)
        #expect(WebMedia.audioExtensions == p.audioExtensions)
        #expect(WebMedia.clickFreeSources == p.clickFreeSources)
        #expect(WebMedia.rawHops == Set(p.rawHops))
        #expect(WebMedia.attachmentHops == Set(p.attachmentHops))
        #expect(WebMedia.autoMaximumBytes == p.autoMaximumBytes)
        #expect(WebMedia.autoTimeoutSeconds == p.autoTimeoutSeconds)
        #expect(WebMedia.maximumBytes == p.maximumBytes)
        #expect(WebMedia.timeoutSeconds == p.timeoutSeconds)
    }

    @Test func everyCaseIsDecidedAsThePolicyFileSays() throws {
        let p = try Self.policy()
        #expect(p.cases.count >= 10)
        for c in p.cases {
            #expect(WebMedia.kind(of: c.src)?.rawValue == c.kind, "kind of \(c.src)")
            #expect((WebMedia.clickFreeHops(c.src) != nil) == c.clickFree, "click-free \(c.src)")
            // A click-free source is always web media: a click-free load of something else would fetch for nothing.
            if c.clickFree { #expect(c.kind != nil, "\(c.src)") }
        }
    }

    /// Every host a click-free load may reach is one the egress gate lists (a hop it refuses would fail the load).
    @Test func everyHopIsAnEgressHost() {
        for host in WebMedia.rawHops.union(WebMedia.attachmentHops) {
            #expect(CmuxEgress.verdict(host) == .listed, "\(host)")
        }
    }

    /// Lawrence, 2026-12-05: "like if the agent sends me a video". A video file an agent names on this Mac (a
    /// recording it just made, a path, a `file://` link) plays with no click in every chat pane, by one rule.
    @Test func everyLocalVideoIsDecidedAsThePolicyFileSays() throws {
        let local = try Self.policy().local
        #expect(WebMedia.localVideoExtensions == Set(local.videoExtensions))
        #expect(WebMedia.deniedFolders == local.deniedFolders)
        #expect(local.cases.count >= 10)
        for c in local.cases {
            let plays = WebMedia.localVideo(c.src, home: local.home, roots: local.roots)
            #expect((plays != nil) == c.plays, "plays \(c.src): \(String(describing: plays))")
            let denied = WebMedia.localPath(c.src, home: local.home).map { WebMedia.isDenied($0, home: local.home) } ?? false
            #expect(denied == c.denied, "denied \(c.src)")
            // A video that plays is always inside a root and never denied.
            if let plays { #expect(local.roots.contains { plays == $0 || plays.hasPrefix($0 + "/") }, "\(plays)") }
        }
    }

    @Test func theContainerIsReadFromTheBytes() {
        func ftyp(_ brand: String) -> Data { Data([0, 0, 0, 0x18]) + Data("ftyp\(brand)".utf8) }
        #expect(WebMedia.container(ftyp("isom")) == "mp4")
        #expect(WebMedia.container(ftyp("qt  ")) == "mov")
        #expect(WebMedia.container(ftyp("M4A ")) == "m4a")
        #expect(WebMedia.container(Data([0x1A, 0x45, 0xDF, 0xA3, 0, 0])) == "webm")
        #expect(WebMedia.container(Data("<html><body>".utf8)) == nil)
        #expect(WebMedia.container(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) == nil)
    }
}
