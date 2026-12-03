import SwiftUI

extension View {
    /// An inset field ground: `surfaceRaised`, radius 14, at least 52 tall, growing with its text.
    public func inputFieldStyle() -> some View {
        modifier(InputFieldStyle())
    }

    /// A card ground: `surface` with the card radius.
    public func cardStyle(padding: CGFloat? = nil) -> some View {
        modifier(CardStyle(padding: padding))
    }
}

private struct InputFieldStyle: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .font(theme.type.body)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(minHeight: theme.metrics.inputHeight)
            .background(theme.colors.surfaceRaised, in: .rect(cornerRadius: theme.metrics.radii.input, style: .continuous))
    }
}

private struct CardStyle: ViewModifier {
    let padding: CGFloat?
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.radii.card, style: .continuous)
        content
            .padding(padding ?? theme.metrics.spacing.l)
            .background(colorScheme == .dark ? AnyShapeStyle(theme.colors.surface) : AnyShapeStyle(theme.colors.surfaceRaised), in: shape)
    }
}

/// One code as a row of boxes over a single hidden field, so paste and one-time-code autofill work.
public struct CodeField: View {
    @Binding var code: String
    let length: Int
    @FocusState private var isFocused: Bool
    @Environment(\.theme) private var theme

    public init(code: Binding<String>, length: Int = 6) {
        _code = code
        self.length = length
    }

    public var body: some View {
        ZStack {
            TextField("", text: Binding(get: { code }, set: { code = Self.normalized($0, length: length) }))
                .textContentType(.oneTimeCode)
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .focused($isFocused)
                .frame(width: 1, height: 1)
                .opacity(0.02)
                .accessibilityLabel(Text("Code"))
                .accessibilityValue(Text(verbatim: code))
            HStack(spacing: theme.metrics.codeBoxGap) {
                ForEach(0..<length, id: \.self) { index in box(at: index) }
            }
            .contentShape(.rect)
            .onTapGesture { isFocused = true }
            .accessibilityHidden(true)
        }
        .onAppear { isFocused = true }
    }

    private func box(at index: Int) -> some View {
        let characters = Array(code)
        let isCurrent = isFocused && index == min(characters.count, length - 1)
        let shape = RoundedRectangle(cornerRadius: theme.metrics.radii.codeBox, style: .continuous)
        return Text(verbatim: index < characters.count ? String(characters[index]) : "")
            .font(theme.type.codeDigit)
            .foregroundStyle(theme.colors.label)
            .frame(width: theme.metrics.codeBoxSize.width, height: theme.metrics.codeBoxSize.height)
            .background(theme.colors.surfaceRaised, in: shape)
            .overlay { shape.strokeBorder(theme.colors.label, lineWidth: isCurrent ? 2 : 0) }
    }

    /// Keeps the first `length` ASCII letters and digits of what was typed, pasted or autofilled, uppercased.
    public static func normalized(_ text: String, length: Int) -> String {
        String(text.uppercased().filter { $0.isASCII && ($0.isNumber || $0.isLetter) }.prefix(length))
    }
}
