import CmuxDesignSystem
import SwiftUI
import UIKit

/// The characters a code field accepts, and how it normalizes what is typed, pasted or autofilled
/// into it.
///
/// Email sign-in codes are six ASCII letters and digits (`FWT88N`). The field shows them
/// uppercase; the case the person types never matters. The keyboard follows the set, so a field
/// can never show a number pad for a code with letters in it.
///
/// ```swift
/// CodeEntryCharacters.alphanumeric.normalized("fwt-88n", length: 6) // "FWT88N"
/// ```
enum CodeEntryCharacters: Sendable, Equatable {
    /// ASCII digits only (`0`-`9`).
    case digits
    /// ASCII letters and digits; letters become uppercase.
    case alphanumeric

    /// Normalizes raw field text to at most `length` accepted characters.
    ///
    /// Characters outside the set (spaces, dashes, non-ASCII letters) drop out before letters are
    /// uppercased, so `ß` never turns into `SS`. When the text holds more accepted characters
    /// than fit (a pasted "Your code is FWT88N"), the last whitespace-separated word with exactly
    /// `length` accepted characters wins; otherwise the text is cut to `length`.
    func normalized(_ raw: String, length: Int) -> String {
        let all = accepted(raw)
        guard all.count > length else { return all }
        let words = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        if let word = words.reversed().map({ accepted(String($0)) }).first(where: { $0.count == length }) {
            return word
        }
        return String(all.prefix(length))
    }

    /// The keyboard for this set: a number pad for digits, an ASCII keyboard for letters and
    /// digits.
    var keyboard: UIKeyboardType { self == .alphanumeric ? .asciiCapable : .numberPad }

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

/// Code entry boxes driven by one hidden text field, so typing, paste and the code iOS offers
/// from Mail or Messages all work. The box the next character lands in has a 2 pt `label` stroke.
/// At accessibility text sizes an even number of boxes sits in two rows.
struct CodeBoxes: View {
    @Binding var text: String
    let length: Int
    let characters: CodeEntryCharacters
    @FocusState private var isFocused: Bool
    /// The boxes grow with the digits' text style.
    @ScaledMetric(relativeTo: .title2) private var scale: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// A box at the default text size.
    private static let boxSize = CGSize(width: 48, height: 56)
    private static let gap = Spacing.s

    /// The box size at this text size: taller with the digits; wider only at accessibility sizes
    /// (two rows), at most 100 pt so three still fit.
    private var scaledBox: CGSize {
        let factor = max(1, scale)
        let width = dynamicTypeSize.isAccessibilitySize ? min(Self.boxSize.width * factor, 100) : Self.boxSize.width
        return CGSize(width: width, height: Self.boxSize.height * factor)
    }

    var body: some View {
        ZStack {
            TextField("", text: Binding(get: { text }, set: { newValue in
                text = characters.normalized(newValue, length: length)
            }))
            .textContentType(.oneTimeCode)
            .keyboardType(characters.keyboard)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .focused($isFocused)
            .frame(width: 1, height: 1)
            .opacity(0.02)
            .accessibilityLabel(Text("Code"))
            // The normalized code (what the boxes show), not the raw field text.
            .accessibilityValue(Text(verbatim: text))
            .accessibilityIdentifier("email.code")

            Group {
                if dynamicTypeSize.isAccessibilitySize, length.isMultiple(of: 2) {
                    // Accessibility sizes: two rows (three and three for a code).
                    VStack(spacing: Self.gap) {
                        row(0..<(length / 2))
                        row((length / 2)..<length)
                    }
                } else {
                    row(0..<length)
                }
            }
            .contentShape(.rect)
            .onTapGesture { isFocused = true }
            .accessibilityHidden(true)
        }
        .onAppear { isFocused = true }
    }

    private func row(_ indices: Range<Int>) -> some View {
        HStack(spacing: Self.gap) {
            ForEach(indices, id: \.self) { index in
                box(at: index)
            }
        }
    }

    private func box(at index: Int) -> some View {
        let typed = Array(text)
        let character = index < typed.count ? String(typed[index]) : ""
        let isCurrent = isFocused && index == min(typed.count, length - 1)
        let shape = RoundedRectangle(cornerRadius: Radius.codeBox, style: .continuous)
        return Text(verbatim: character)
            .font(Typeface.codeDigit)
            .foregroundStyle(Palette.label)
            .frame(width: scaledBox.width, height: scaledBox.height)
            .background(Palette.surfaceRaised, in: shape)
            .overlay { shape.strokeBorder(Palette.label, lineWidth: isCurrent ? 2 : 0) }
            .animationUnlessReduceMotion(Motion.snap.animation, value: isCurrent)
    }
}
