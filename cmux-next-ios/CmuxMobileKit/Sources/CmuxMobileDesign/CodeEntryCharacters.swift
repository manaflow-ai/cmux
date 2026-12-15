import Foundation
#if os(iOS)
import UIKit
#endif

/// The characters a ``CodeBoxes`` field accepts, and how it normalizes what is
/// typed, pasted or autofilled into it.
///
/// Email sign-in codes are six ASCII letters and digits (`FWT88N`): Stack Auth
/// generates them lowercase and the email shows them uppercase. The field shows
/// them uppercase, and `CmuxAuthRuntime` lowercases them before it verifies,
/// so the case the user types never matters. The keyboard follows the set
/// (``keyboard``), so a field can never show a number pad for a code with
/// letters in it.
///
/// ```swift
/// CodeEntryCharacters.alphanumeric.normalized("fwt-88n", length: 6) // "FWT88N"
/// ```
public enum CodeEntryCharacters: Sendable, Equatable {
    /// ASCII digits only (`0`-`9`).
    case digits
    /// ASCII letters and digits; letters become uppercase.
    case alphanumeric

    /// Normalizes raw field text to at most `length` accepted characters.
    ///
    /// Full-width characters and non-ASCII decimal digits fold to ASCII first
    /// (``folded(_:)``). Characters outside the set (spaces, dashes, non-ASCII letters) drop out
    /// before letters are uppercased, so `ß` never turns into `SS`. When the text
    /// holds more accepted characters than fit (a pasted "Your code is FWT88N.
    /// If you didn't ask for it, ignore this email."), the code is the word that
    /// fits (``codeWord(in:length:)``); with none, the text is cut to `length`
    /// (a seventh key on a full code).
    /// - Parameters:
    ///   - raw: The field text after an edit, paste or autofill.
    ///   - length: The number of boxes.
    /// - Returns: The normalized code, at most `length` characters.
    public func normalized(_ raw: String, length: Int) -> String {
        let raw = Self.folded(raw)
        let all = accepted(raw)
        guard all.count > length else { return all }
        return codeWord(in: raw, length: length) ?? String(all.prefix(length))
    }

    /// The code in a longer text: of the whitespace-separated words with exactly
    /// `length` accepted characters, the last one with no lowercase letter (the
    /// email writes its code in capitals), else the last run of words in
    /// capitals and digits that together make one code ("Your code is FWT 88N",
    /// "Your code: 123 456"), else the last word with a digit ("fwt-88n"), else
    /// the last of any kind. "ignore" and "10:30pm" fit six boxes too, so a code
    /// in capitals wins over both.
    private func codeWord(in raw: String, length: Int) -> String? {
        let words = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let fitting = words.reversed().filter { accepted(String($0)).count == length }
        if let word = fitting.first(where: { !Self.hasLowercase($0) }) { return accepted(String(word)) }
        if let group = codeGroup(in: words, length: length) { return group }
        let word = fitting.first(where: Self.hasDigit) ?? fitting.first
        return word.map { accepted(String($0)) }
    }

    /// The last run of two or more words, none with a lowercase letter, whose
    /// accepted characters make exactly `length`: a code written in groups
    /// ("FWT 88N", "ABCD EFGH"). Words with nothing accepted in them (a spaced
    /// dash, "FWT - 88N") may sit inside the run, never at its ends.
    private func codeGroup(in words: [Substring], length: Int) -> String? {
        let counts = words.map { accepted(String($0)).count }
        for end in words.indices.reversed() where counts[end] > 0 && !Self.hasLowercase(words[end]) {
            var total = 0
            for start in stride(from: end, through: 0, by: -1) {
                guard !Self.hasLowercase(words[start]) else { break }
                total += counts[start]
                if total > length { break }
                if total == length, start < end, counts[start] > 0 {
                    return words[start...end].map { accepted(String($0)) }.joined()
                }
            }
        }
        return nil
    }

    /// The code after a paste (the edit menu's Paste, the Paste button,
    /// Command-V) into boxes that hold `current`.
    ///
    /// A paste that holds a whole code (a copied "Your code is FWT88N")
    /// replaces what is in the boxes: it is the code from the email, not more
    /// characters after the ones typed. A part of a code goes after them. A
    /// longer text with no word that fits (a copied link) leaves the boxes as
    /// they are, rather than filling them with its first characters and
    /// verifying those.
    /// - Parameters:
    ///   - pasted: The pasteboard's text.
    ///   - current: The normalized code in the boxes.
    ///   - length: The number of boxes.
    /// - Returns: The normalized code, at most `length` characters.
    public func pasted(_ pasted: String, into current: String, length: Int) -> String {
        let pasted = Self.folded(pasted)
        let code = accepted(pasted)
        if code.count > length { return codeWord(in: pasted, length: length) ?? current }
        if code.count == length { return code }
        return normalized(current + code, length: length)
    }

    /// Whether the set has letters, so the field needs a keyboard with letters.
    public var hasLetters: Bool { self == .alphanumeric }

    #if os(iOS)
    /// The keyboard for this set: a number pad for digits, an ASCII keyboard
    /// for letters and digits.
    public var keyboard: UIKeyboardType { hasLetters ? .asciiCapable : .numberPad }
    #endif

    private static func hasLowercase(_ word: Substring) -> Bool {
        word.unicodeScalars.contains { (97...122).contains($0.value) }
    }

    private static func hasDigit(_ word: Substring) -> Bool {
        word.unicodeScalars.contains { (48...57).contains($0.value) }
    }

    /// Text as the field reads it: compatibility forms folded (full-width
    /// `ＦＷＴ８８Ｎ` from a CJK keyboard is `FWT88N`) and every decimal digit
    /// made ASCII (an Arabic-region number pad and SMS write `١٢٣٤٥٦`, Persian
    /// `۱۲۳۴۵۶`, Devanagari `१२३४५६`). Letters outside ASCII stay as they are,
    /// so ``accepted(_:)`` still drops them.
    static func folded(_ raw: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in raw.precomposedStringWithCompatibilityMapping.unicodeScalars {
            if scalar.value > 127, scalar.properties.numericType == .decimal,
               let value = scalar.properties.numericValue, let digit = Unicode.Scalar(48 + UInt32(value)) {
                result.append(digit)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    private func accepted(_ raw: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 48...57:
                result.append(scalar)
            case 65...90 where self == .alphanumeric:
                result.append(scalar)
            case 97...122 where self == .alphanumeric:
                if let upper = Unicode.Scalar(scalar.value - 32) { result.append(upper) }
            default:
                continue
            }
        }
        return String(result)
    }
}
