@testable import CmuxNextControl
import Foundation
import Testing

/// Session qualifiers (data-model.md 1.3) and their cost: the control snapshot publish names every session on each
/// frame with a change, so a long session or machine name must cost what the qualifier keeps (cmuxterm-hq
/// hang-watch 7b82781818: 5-7 s main-thread hangs in `token` on cosmic-gray).
struct ControlSessionNamingTests {
    private let naming = ControlSessionNaming.shared

    @Test func aNameBecomesOneLowercaseToken() {
        #expect(naming.token("Build Box") == "build-box")
        #expect(naming.token("  cmux: dev // box  ") == "cmux-dev-box")
        #expect(naming.token("leo@cosmic-gray.local") == "leo-cosmic-gray.local")
        #expect(naming.token("a_b.c-d") == "a_b.c-d")
        #expect(naming.token("trailing-.") == "trailing")
    }

    @Test func noTokenForNothingOrANumber() {
        #expect(naming.token(nil) == nil)
        #expect(naming.token("") == nil)
        #expect(naming.token("!!!") == nil)
        #expect(naming.token("12345") == nil)
    }

    @Test func nonASCIIIsASeparatorUnlessItLowersToASCII() {
        #expect(naming.token("café bar") == "caf-bar")
        #expect(naming.token("İstanbul") == "i-stanbul") // `İ` lowers to `i` and a combining dot, as `lowercased()` gives
        #expect(naming.token("\u{212A}ilo") == "kilo") // KELVIN SIGN lowers to `k`
        #expect(naming.token("🚀 rocket") == "rocket")
    }

    @Test func aTokenKeepsAtMost48Characters() {
        let name = String(repeating: "abcdefgh ", count: 20)
        let token = naming.token(name)
        #expect(token == String(String(repeating: "abcdefgh-", count: 6).prefix(48)).trimmingCharacters(in: CharacterSet(charactersIn: "-")))
        #expect((token?.count ?? 0) <= ControlSessionNaming.maxTokenLength)
    }

    @Test func aTokenMatchesTheWholeNameLowering() {
        // The bounded scan gives what lowering the whole name and keeping 48 characters gave.
        for name in ["Mac mini (Leo's)", "cmux-dev-backend-1.us-central1-b.c.example.internal", String(repeating: "Ab_", count: 30) + "!",
                     "x" + String(repeating: " ", count: 100) + "y", "ÀÉÎõü-ascii"] {
            #expect(naming.token(name) == Self.wholeNameToken(name), "\(name)")
        }
    }

    @Test func aHugeNameCostsWhatTheTokenKeeps() {
        // 32 MB: the whole-name lowering took seconds; the bounded scan reads 48 characters.
        let name = String(repeating: "Cosmic Gray ", count: 32 << 20 / 12)
        let started = ContinuousClock.now
        for _ in 0..<1_000 { _ = naming.token(name) }
        let elapsed = ContinuousClock.now - started
        #expect(naming.token(name) == "cosmic-gray-cosmic-gray-cosmic-gray-cosmic-gray")
        #expect(elapsed < .milliseconds(250), "1000 tokens of a 32 MB name took \(elapsed)")
    }

    @Test func aHostKeepsItsFirstLabel() {
        #expect(ControlSessionNaming.firstLabel("cmux-dev-backend-1.us-central1-b.c.example.internal") == "cmux-dev-backend-1")
        #expect(ControlSessionNaming.firstLabel(".hidden.example") == "hidden")
        #expect(ControlSessionNaming.firstLabel("...") == "...")
        #expect(ControlSessionNaming.firstLabel("plain") == "plain")
        let huge = "cosmic-gray" + String(repeating: ".example", count: 4 << 20)
        let started = ContinuousClock.now
        for _ in 0..<1_000 { _ = ControlSessionNaming.firstLabel(huge) }
        #expect(ContinuousClock.now - started < .milliseconds(250))
        #expect(ControlSessionNaming.firstLabel(huge) == "cosmic-gray")
    }

    @Test func sharedNamesAndReservedWordsTakeAnIDPrefix() {
        let qualifiers = naming.qualifiers([
            .init(id: "aaaaaaaa-1111-4000-8000-000000000001", name: "box"),
            .init(id: "bbbbbbbb-2222-4000-8000-000000000002", name: "Box"),
            .init(id: "cccccccc-3333-4000-8000-000000000003", name: "Workspace"),
            .init(id: "dddddddd-4444-4000-8000-000000000004", name: "solo"),
        ])
        #expect(qualifiers["aaaaaaaa-1111-4000-8000-000000000001"] == "box-aaaaaaaa")
        #expect(qualifiers["bbbbbbbb-2222-4000-8000-000000000002"] == "box-bbbbbbbb")
        #expect(qualifiers["cccccccc-3333-4000-8000-000000000003"] == "workspace-cccccccc")
        #expect(qualifiers["dddddddd-4444-4000-8000-000000000004"] == "solo")
    }

    /// The pre-fix token: lower the whole name, keep 48 characters.
    private static func wholeNameToken(_ name: String) -> String? {
        var out = ""
        var pendingDash = false
        for scalar in name.lowercased().unicodeScalars {
            let keep = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "." || scalar == "_" || scalar == "-"
            if keep {
                if pendingDash, !out.isEmpty { out.append("-") }
                pendingDash = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
        }
        out = String(out.prefix(48))
        while out.hasSuffix("-") || out.hasSuffix(".") { out.removeLast() }
        return out.isEmpty || Int(out, radix: 10) != nil ? nil : out
    }
}
