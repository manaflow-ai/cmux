import SwiftUI
import UIKit

extension View {
    /// Glass circle for a floating control outside a toolbar.
    public func glassCircle(interactive: Bool = true) -> some View {
        glassEffect(interactive ? .regular.interactive() : .regular, in: .circle)
    }

    /// Glass capsule for banners, toasts and secondary buttons.
    public func glassCapsule(interactive: Bool = false) -> some View {
        glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
    }

    /// The composer card: glass, radius 24, with a 1 pt `separator` stroke under Increase Contrast.
    public func composerGlass() -> some View {
        modifier(ComposerGlass())
    }

    /// An inset input field's background: `surfaceRaised`, radius 14, at least 52 pt tall,
    /// growing with its text so it never clips.
    public func inputFieldSurface() -> some View {
        padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.roomy)
            .frame(minHeight: Sizing.input)
            .background(Palette.surfaceRaised, in: .rect(cornerRadius: Radius.input, style: .continuous))
    }
}

private struct ComposerGlass: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.composer, style: .continuous)
        content
            .glassEffect(.regular, in: shape)
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(Palette.separator, lineWidth: 1)
                }
            }
    }
}

/// What a code-entry field accepts.
public enum CodeEntryCharacters: Sendable, Equatable {
    /// Digits only (a pairing code): the number pad.
    case digits
    /// Digits and letters, uppercased (an emailed sign-in code): the ASCII keyboard.
    case alphanumeric

    /// `raw` as the field holds it: accepted characters only, uppercased, at most `length`.
    /// A pasted line that holds a word of exactly `length` characters gives that word (the code
    /// in "Your code is 4F7K2Q"), not the line's first characters.
    public func normalized(_ raw: String, length: Int) -> String {
        let all = accepted(raw)
        guard all.count > length else { return all }
        let words = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        if let word = words.reversed().map({ accepted(String($0)) }).first(where: { $0.count == length }) {
            return word
        }
        return String(all.prefix(length))
    }

    public var hasLetters: Bool { self == .alphanumeric }

    public var keyboard: UIKeyboardType { hasLetters ? .asciiCapable : .numberPad }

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

/// Code entry boxes driven by one hidden `TextField`: six boxes for an emailed code,
/// `groups: [4, 4]` with a dash for Mac pairing. The box being typed has a 2 pt `label` stroke.
public struct CodeBoxes: View {
    @Binding var text: String
    let groups: [Int]
    let characters: CodeEntryCharacters
    let contentType: UITextContentType?
    let boxSize: CGSize
    let focusesOnAppear: Bool
    let fieldIdentifier: String
    @FocusState private var isFocused: Bool
    /// The boxes grow with the digits' text style.
    @ScaledMetric(relativeTo: .title2) private var scale: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// - Parameters:
    ///   - text: The code, normalized by `characters`.
    ///   - groups: Box counts per group, joined by a dash.
    ///   - characters: The accepted characters; also picks the keyboard. No default, so each
    ///     caller states what its code holds.
    ///   - contentType: `.oneTimeCode` so iOS offers the code from Mail or Messages.
    ///   - boxSize: The box size at the default text size.
    ///   - focusesOnAppear: The keyboard comes up with the boxes.
    ///   - fieldIdentifier: The hidden field's accessibility identifier, for tests; none by
    ///     default.
    public init(
        text: Binding<String>,
        groups: [Int] = [6],
        characters: CodeEntryCharacters,
        contentType: UITextContentType? = .oneTimeCode,
        boxSize: CGSize = Sizing.codeBox,
        focusesOnAppear: Bool = true,
        fieldIdentifier: String = ""
    ) {
        _text = text
        self.groups = groups
        self.characters = characters
        self.contentType = contentType
        self.boxSize = boxSize
        self.focusesOnAppear = focusesOnAppear
        self.fieldIdentifier = fieldIdentifier
    }

    private var length: Int { groups.reduce(0, +) }

    /// The box size at this text size: taller with the digits; wider only at accessibility
    /// sizes (two rows), at most 100 pt so three still fit.
    private var scaledBox: CGSize {
        let factor = max(1, scale)
        let width = dynamicTypeSize.isAccessibilitySize ? min(boxSize.width * factor, 100) : boxSize.width
        return CGSize(width: width, height: boxSize.height * factor)
    }

    public var body: some View {
        ZStack {
            TextField("", text: Binding(get: { text }, set: { text = characters.normalized($0, length: length) }))
                .textContentType(contentType)
                .keyboardType(characters.keyboard)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .focused($isFocused)
                .frame(width: 1, height: 1)
                .opacity(0.02)
                .accessibilityLabel("Code")
                // The normalized code (what the boxes show), not the raw field text.
                .accessibilityValue(Text(verbatim: text))
                .accessibilityIdentifier(fieldIdentifier)

            Group {
                if dynamicTypeSize.isAccessibilitySize, groups.count == 1, length.isMultiple(of: 2) {
                    // Accessibility sizes: two rows (three and three for a code).
                    VStack(spacing: Sizing.codeBoxGap) {
                        ForEach(0..<2, id: \.self) { row in
                            HStack(spacing: Sizing.codeBoxGap) {
                                ForEach((row * length / 2)..<((row + 1) * length / 2), id: \.self) { index in
                                    box(at: index)
                                }
                            }
                        }
                    }
                } else {
                    HStack(spacing: Sizing.codeBoxGap) {
                        ForEach(Array(groups.enumerated()), id: \.offset) { groupIndex, count in
                            if groupIndex > 0 {
                                Text(verbatim: "-").font(Typeface.body).foregroundStyle(Palette.label3)
                            }
                            let start = groups.prefix(groupIndex).reduce(0, +)
                            ForEach(start..<(start + count), id: \.self) { index in
                                box(at: index)
                            }
                        }
                    }
                }
            }
            .contentShape(.rect)
            .onTapGesture { isFocused = true }
            .accessibilityHidden(true)
        }
        .onAppear { if focusesOnAppear { isFocused = true } }
    }

    private func box(at index: Int) -> some View {
        let typed = Array(text)
        let character = index < typed.count ? String(typed[index]) : ""
        let isCurrent = isFocused && index == min(typed.count, length - 1)
        return Text(verbatim: character)
            .font(Typeface.codeDigit)
            .foregroundStyle(Palette.label)
            .frame(width: scaledBox.width, height: scaledBox.height)
            .background(Palette.surfaceRaised, in: .rect(cornerRadius: Radius.codeBox, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.codeBox, style: .continuous)
                    .strokeBorder(Palette.label, lineWidth: isCurrent ? Sizing.selectionStroke : 0)
            }
            .animation(Motion.snap.animation.unlessReduceMotion, value: isCurrent)
    }
}
