import AppKit
@testable import CmuxHomeCore
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MessagesLabHome

/// The before/after picture of the quote above a reply (user, Oct 28, against macOS 27 Messages):
/// the real Home view over the mock owner, my message, another of mine, then two Chief replies
/// to the first, so the reply gets the quote of my root with "2 Replies" and the arc. Drawn dark
/// and light at 628 pt side by side in `.build/home-reply-quote.png` (a fleet step returns it with
/// `--artifact`). It checks only that both drew; `HomeReplyQuoteParityTests` checks the geometry.
@MainActor @Suite(.serialized) struct HomeReplyQuoteCaptureTests {
    static let root = MessageID("msg_quote_root")

    func render(light: Bool) async throws -> CGImage? {
        let saved = Fixture.lightAppearance
        Fixture.lightAppearance = light
        defer { Fixture.lightAppearance = saved }
        let rig = try await HomeChatRig(history: 0, width: 628, height: 1250)
        defer { rig.stop() }
        let conversation = HomeChatRig.conversation
        func post(_ id: MessageID, author: ParticipantID, _ text: String, replyTo: MessageID? = nil, threadRoot: MessageID? = nil) throws {
            let summary = try #require(rig.store.summary(conversation))
            let rev = rig.store.mirror.revision(of: .conversation(conversation)) + 1
            rig.store.handle(.message(CmuxHomeCore.Message(id: id, conversation: conversation, seq: summary.lastSeq + 1,
                                                           clientMessageID: IdempotencyKey(id.rawValue), author: author, parts: [.text(text)],
                                                           createdAt: Date(), replyTo: replyTo.map { CmuxHomeCore.PartRef(message: $0) },
                                                           threadRoot: threadRoot ?? replyTo), rev: rev))
        }
        // 1. Outgoing root + later inline thread continuation (Screenshots 1 & 2: outlined blue quote + loop-de-loop connector)
        try post(Self.root, author: rig.me, "i wna come up with a thielian truth like opposite of humility is it arrogance, but rather tenaciousness or confidence")
        let chiefRoot = MessageID("msg_quote_chief_root")
        try post(chiefRoot, author: rig.chief, "LEAP is back, and it's a real deal. Their CIO wants to buy Pro and asked for the SOC 2, DPA, pentest summary and AI data policies.")
        try post(MessageID("msg_quote_reply"), author: rig.chief, "First angle: confidence is quiet; arrogance performs.", replyTo: Self.root)
        try post(MessageID("msg_quote_between"), author: rig.me, "unrelated check-in")
        let myInline = MessageID("msg_quote_inline")
        try post(myInline, author: rig.me, "define epidemic", replyTo: Self.root, threadRoot: Self.root)
        try post(MessageID("msg_quote_loop"), author: rig.chief,
                 "Epidemic: a disease or problem that hits far more people than expected, in a given place and time.",
                 replyTo: myInline, threadRoot: Self.root)
        // 2. Direct short-bubble reply (Screenshot 4: short partial top-left arc)
        let shortRoot = MessageID("msg_quote_short")
        try post(shortRoot, author: rig.me, "is it faster than a kvm whatever thing")
        try post(MessageID("msg_quote_short_reply"), author: rig.chief,
                 "Reading \"kvm thing\" as KVM VMs / microVMs like Firecracker. Seccomp runs on the host kernel so overhead is tiny.",
                 replyTo: shortRoot)
        // 3. Direct tall-bubble reply (Screenshot 3: full top-left elbow + vertical stem)
        let tallRoot = MessageID("msg_quote_tall")
        try post(tallRoot, author: rig.me, "Last login: Sat Dec 5 13:28:39\ncmux in ~ λ cmux --version\ncmux 1.0.0 (a53b5c9cc97bd62)\napp a6b31a1\ncmux in ~ λ")
        try post(MessageID("msg_quote_tall_reply"), author: rig.chief,
                 "Got it, cmux CLI 1.0.0, app a6b31a1. What do you want done with it?",
                 replyTo: tallRoot)
        // 4. Outgoing reply to Chief's earlier message (Screenshot 5: outlined gray quote + bottom-left L-connector)
        try post(MessageID("msg_quote_to_chief"), author: rig.me, "bug austin the hell out of this. everything. be super aggressive.", replyTo: chiefRoot)
        // 5. Adjacent incoming root -> outgoing reply -> Chief incoming reply in same thread (vertical stem + loop + indented 2 Replies)
        let adjChief = MessageID("msg_quote_adj_chief")
        let adjMe = MessageID("msg_quote_adj_me")
        try post(adjChief, author: rig.chief, "Another blocked paying customer: Jose Diaz (Pro) has a Cloud team stuck on the free plan.")
        try post(adjMe, author: rig.me, "im confused", replyTo: adjChief, threadRoot: adjChief)
        try post(MessageID("msg_quote_adj_reply"), author: rig.chief,
                 "Plainly: a customer named Jose Diaz pays for cmux Pro, but his cloud team shows free.",
                 replyTo: adjMe, threadRoot: adjChief)
        // Row bitmaps draw off main: give them a few frames.
        for _ in 0..<12 {
            rig.frame()
            try await Task.sleep(for: .milliseconds(150))
        }
        guard let layer = rig.view.layer else { return nil }
        let scale: CGFloat = 2
        let size = rig.view.bounds.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    @Test func theQuoteDarkAndLight() async throws {
        let dark = try #require(try await render(light: false))
        let light = try #require(try await render(light: true))
        let gap = 40
        guard let ctx = CGContext(data: nil, width: dark.width + gap + light.width, height: max(dark.height, light.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { Issue.record("no context"); return }
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.draw(dark, in: CGRect(x: 0, y: ctx.height - dark.height, width: dark.width, height: dark.height))
        ctx.draw(light, in: CGRect(x: dark.width + gap, y: ctx.height - light.height, width: light.width, height: light.height))
        let image = try #require(ctx.makeImage())
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let out = package.appendingPathComponent(".build/home-reply-quote.png")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dest = try #require(CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }
}
