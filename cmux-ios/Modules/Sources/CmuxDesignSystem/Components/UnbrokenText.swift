import SwiftUI
import UIKit

/// Text that never breaks inside a word: when the longest word is wider than the line, the whole
/// text shrinks (to half its size at most) until that word fits, then wraps between words.
///
/// For a title that must stay readable at accessibility text sizes (a settings row's title, a
/// person's name), where the system would otherwise cut a word in two.
public struct UnbrokenText: View {
    let text: String
    let style: UIFont.TextStyle
    let weight: Font.Weight
    let alignment: Alignment
    @State private var width: CGFloat = 0
    /// Read so a live text size change redraws the text at the new size.
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(_ text: String, style: UIFont.TextStyle = .body, weight: Font.Weight = .regular, alignment: Alignment = .leading) {
        self.text = text
        self.style = style
        self.weight = weight
        self.alignment = alignment
    }

    /// How much the text shrinks so its longest word (`longest` wide) fits a line `width` wide:
    /// 1 when it fits or the width is not known yet, never under `leastScale`.
    public nonisolated static func scale(longestWord longest: CGFloat, lineWidth width: CGFloat) -> CGFloat {
        width > 0 && longest > width ? max(leastScale, (width - 1) / longest) : 1
    }

    /// The smallest the text gets: half its size.
    public nonisolated static let leastScale: CGFloat = 0.5

    public var body: some View {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize
        let measure = UIFont.systemFont(ofSize: base, weight: weight == .semibold ? .semibold : weight == .bold ? .bold : .regular)
        let longest = text.split(whereSeparator: \.isWhitespace)
            .map { (String($0) as NSString).size(withAttributes: [.font: measure]).width }
            .max() ?? 0
        Text(verbatim: text)
            .font(.system(size: base * Self.scale(longestWord: longest, lineWidth: width), weight: weight))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: alignment)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
