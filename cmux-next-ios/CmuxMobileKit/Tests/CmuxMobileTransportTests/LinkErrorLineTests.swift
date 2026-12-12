import CmuxMobileTransport
import Foundation
import Testing

/// Aziz, 2026-12-05, on the pill under an agent chat's title reading "reconnecting to the Mac":
/// "reconnecting to mac should start with capital R". A link error has two forms: the lower-case
/// fragment that follows a line's own words ("WebRTC failed: …", ``LinkError/displayReason``) and the
/// line said on its own (``LinkError/displayLine(macName:)``), which starts with a capital and names
/// the Mac when the caller knows it.
@Suite struct LinkErrorLineTests {
    /// Every code with copy of its own, a timeout of each kind, and codes without.
    static let codes = [
        "timeout", "reply_timeout", "write_timeout", "not_admitted", "offline", LinkError.unauthorized,
        LinkError.networkBlocked, LinkError.tailscaleOffPhone, LinkError.tailscaleOffMac,
        LinkError.tailscaleUnreachable, LinkError.tailscaleNoAnswer, LinkError.tailscaleUnsupported,
        "eof", "closed", "no-link", "pairing", "",
    ]
    /// Messages a link error can carry: none, a code-like dump, a network block's record, and the
    /// Mac's own sentence.
    static let messages = ["", "bad_key", #"{"relay":"tls_rejected"}"#, "Connection changed. Try again."]

    func startsWithCapital(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        return CharacterSet.uppercaseLetters.contains(first)
    }

    @Test func everyCodesStandaloneLineStartsWithACapital() {
        for code in Self.codes {
            for message in Self.messages {
                let error = LinkError(code: code, message: message)
                for mac in [nil, "Studio Mac", "", "  "] as [String?] {
                    let line = error.displayLine(macName: mac)
                    #expect(startsWithCapital(line), "\(code) / \(message) / \(mac ?? "nil"): \(line)")
                    #expect(!line.contains("_") && !line.contains("{"), "a code shows in \(line)")
                    // The Mac's own sentence keeps its period; the app's own lines have none.
                    if !message.hasSuffix(".") { #expect(!line.hasSuffix("."), "a line, not a sentence: \(line)") }
                }
            }
        }
    }

    /// The Mac's name is said as it is, at the start too: a name keeps its own case.
    @Test func aMacsNameKeepsItsCase() {
        #expect(LinkError(code: "offline", message: "").displayLine(macName: "mini") == "mini is offline")
        #expect(LinkError(code: "timeout", message: "").displayLine(macName: "mini") == "Reconnecting to mini…")
    }

    @Test func aTimeoutSaysItIsReconnecting() {
        for code in ["timeout", "reply_timeout", "write_timeout"] {
            // Its raw message is a diagnostic, never shown, however it reads.
            let error = LinkError(code: code, message: "The Mac took a while. Retry.")
            #expect(error.displayLine() == "Reconnecting to your Mac…")
            #expect(error.displayLine(macName: "Studio Mac") == "Reconnecting to Studio Mac…")
        }
        #expect(LinkError.reconnectingLine() == "Reconnecting to your Mac…")
        #expect(LinkError.reconnectingLine(macName: " Studio Mac ") == "Reconnecting to Studio Mac…")
    }

    @Test func eachCodeHasItsWords() {
        func line(_ code: String, _ mac: String? = nil) -> String { LinkError(code: code, message: "").displayLine(macName: mac) }
        #expect(line("offline") == "Your Mac is offline")
        #expect(line("offline", "Studio Mac") == "Studio Mac is offline")
        #expect(line("not_admitted") == "Your Mac refused this iPhone")
        #expect(line("not_admitted", "Studio Mac") == "Studio Mac refused this iPhone")
        #expect(line(LinkError.unauthorized) == "The cmux service refused the request")
        #expect(line(LinkError.tailscaleOffPhone) == "Tailscale is off on this iPhone")
        #expect(line(LinkError.tailscaleOffMac, "Studio Mac") == "Tailscale is off on Studio Mac")
        #expect(line(LinkError.tailscaleUnreachable) == "Your Mac isn't reachable on your tailnet")
        #expect(line(LinkError.tailscaleNoAnswer, "Studio Mac") == "Studio Mac can't take Tailscale Only yet")
        #expect(line(LinkError.tailscaleUnsupported) == "Tailscale Only isn't available yet")
        #expect(line("eof") == "Couldn't connect to your Mac")
        #expect(line("eof", "Studio Mac") == "Couldn't connect to Studio Mac")
        // A network block says what blocks it and the one thing to do, as the Mac's header does.
        #expect(LinkError(code: LinkError.networkBlocked, message: #"{"relay":"tls_rejected"}"#).displayLine()
            == NetworkBlock(relay: "tls_rejected").statusLine)
        // The Mac's own sentence is said as it is.
        #expect(LinkError(code: "eof", message: "Connection changed. Try again.").displayLine() == "Connection changed. Try again.")
    }

    /// The fragments that follow a line's own words keep their lower case (each line that shows
    /// one starts with its own capital: "WebRTC failed: the Mac is offline").
    @Test func theFragmentsStayLowerCase() {
        #expect(LinkError(code: "timeout", message: "").displayReason == "reconnecting to the Mac")
        #expect(LinkError(code: "timeout", message: "").displayReason == LinkError.timeoutReason)
        #expect(LinkError(code: "offline", message: "").displayReason == "the Mac is offline")
        #expect(LinkError(code: "not_admitted", message: "").displayReason == "the Mac refused this phone")
        #expect(LinkError(code: "eof", message: "").displayReason == "the connection to the Mac failed")
    }
}
