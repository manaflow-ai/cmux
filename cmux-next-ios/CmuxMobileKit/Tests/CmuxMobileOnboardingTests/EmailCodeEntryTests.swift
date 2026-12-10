import CmuxMobileDesign
import Testing
@testable import CmuxMobileOnboarding

/// TestFlight, Nov 5: the emailed sign-in code was `FWT88N`, but the code boxes
/// showed a number pad and dropped every letter, so nobody with a letter in their
/// code could sign in. The field must take the codes Stack Auth sends.
@Suite struct EmailCodeEntryTests {
    let entry = EmailCodeEntry()

    @Test func takesTheLettersInAnEmailedCode() {
        #expect(entry.normalized("FWT88N") == "FWT88N")
        #expect(entry.isComplete(entry.normalized("FWT88N")))
    }

    @Test func showsAKeyboardWithLetters() {
        #expect(entry.characters.hasLetters)
    }

    @Test(arguments: [
        ("fwt88n", "FWT88N"),      // typed lowercase, autocapitalization off
        ("FWT 88N", "FWT88N"),     // pasted with a space
        ("fwt-88n", "FWT88N"),     // pasted with a dash
        (" FWT88N\n", "FWT88N"),   // pasted with whitespace around it
        ("FWT88N7", "FWT88N"),     // one more key after the code is full
        ("Your code is FWT88N", "FWT88N"), // a whole pasted sentence
    ])
    func normalizesPastedAndTypedCodes(raw: String, expected: String) {
        #expect(entry.normalized(raw) == expected)
    }

    @Test func dropsNonASCIILettersInsteadOfExpandingThem() {
        // "ß".uppercased() is "SS"; uppercasing before filtering would add letters.
        #expect(entry.normalized("ßé12") == "12")
    }

    /// Aziz, 2026-12-05: a copied code could not be pasted into the boxes. A
    /// paste goes through ``CodeEntryCharacters/pasted(_:into:length:)``: a
    /// whole code in the pasted text fills the boxes, whatever was typed before.
    @Test(arguments: [
        ("Your code is fwt-88n", "", "FWT88N"), // the email's line, copied whole
        ("FWT88N", "AB", "FWT88N"),             // a whole code replaces what was typed
        ("88n", "FWT", "FWT88N"),               // part of a code goes after it
        ("fwt", "", "FWT"),                     // part of a code into empty boxes
        ("!!", "FWT", "FWT"),                   // nothing to paste keeps the boxes
        // More of the email than the code: "ignore" fits six boxes too, but the
        // code is the word written like one.
        ("Your code is FWT88N. If you didn't ask for it, you can safely ignore this email.", "", "FWT88N"),
        ("Your sign-in code\n\nFWTXQN\n\nIt expires in 10 minutes. Please ignore it otherwise.", "", "FWTXQN"),
        // A time fits six boxes too ("1030PM"); the code in capitals wins.
        ("Your code is FWT88N, valid until 10:30pm.", "", "FWT88N"),
        // A copied link has no word that fits: the boxes stay as they were,
        // never filled with "HTTPSC" and verified.
        ("https://cmux.com/auth/sign-in?code=fwt88n&state=1", "FW", "FW"),
    ])
    func pastesFillTheBoxes(text: String, current: String, expected: String) {
        #expect(pasted(text, into: current) == expected)
    }

    private func pasted(_ text: String, into current: String) -> String {
        entry.characters.pasted(text, into: current, length: entry.length)
    }

    /// The step verifies when the code is complete, so a pasted code verifies
    /// at once, as the sixth typed character does.
    @Test func aPastedCodeVerifiesAtOnce() {
        #expect(entry.isComplete(pasted("Your code is fwt-88n", into: "")))
        #expect(!entry.isComplete(pasted("fwt", into: "")))
    }

    /// The Mac pairing layout (4 + 4 boxes) takes its code with or without the dash.
    @Test(arguments: [("ABCD-EFGH", "ABCDEFGH"), ("abcd efgh", "ABCDEFGH"), ("Pairing code: ABCD-EFGH", "ABCDEFGH")])
    func pairingCodesPaste(text: String, expected: String) {
        #expect(CodeEntryCharacters.alphanumeric.pasted(text, into: "", length: 8) == expected)
    }

    @Test func digitOnlyCodesStillWork() {
        #expect(entry.normalized("424242") == "424242")
        #expect(CodeEntryCharacters.digits.normalized("4a2b4c", length: 6) == "424")
        #expect(!CodeEntryCharacters.digits.hasLetters)
    }
}
