#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A wrapped name or status line is as tall in the Metal list as the cell's SwiftUI `Text`, line for line, at every
/// Dynamic Type size: at AX-L each wrapped line sat 2 px (name) or 1 px (status) higher, and the rows under it as
/// much again (4% of the screen's pixels differed); with the line height rounded up, 1-2 pt off at Large and AX4-5.
@MainActor
@Suite struct WorkspacesMetalLinePitchTests {
    static let sizes: [DynamicTypeSize] = [.large, .xxxLarge, .accessibility1, .accessibility2, .accessibility3,
                                           .accessibility4, .accessibility5]

    static func category(_ size: DynamicTypeSize) -> UIContentSizeCategory {
        switch size {
        case .xxxLarge: .extraExtraExtraLarge
        case .accessibility1: .accessibilityMedium
        case .accessibility2: .accessibilityLarge
        case .accessibility3: .accessibilityExtraLarge
        case .accessibility4: .accessibilityExtraExtraLarge
        case .accessibility5: .accessibilityExtraExtraExtraLarge
        default: .large
        }
    }

    /// `Text` of `lines` wrapped lines (one word a line), as the hosting view sizes it on a 3x screen.
    static func swiftUIHeight(_ font: Font, uiFont: UIFont, size: DynamicTypeSize, lines: Int) -> CGFloat {
        let word = "Agjy"
        let wordWidth = (word as NSString).size(withAttributes: [.font: uiFont]).width
        let text = Text(Array(repeating: word, count: 8).joined(separator: " "))
            .font(font).lineLimit(lines)
            .frame(width: (wordWidth * 1.5).rounded(.up), alignment: .leading)
            .environment(\.dynamicTypeSize, size)
            .environment(\.displayScale, 3)
        let host = UIHostingController(rootView: text)
        host.traitOverrides.displayScale = 3
        return host.sizeThatFits(in: CGSize(width: 400, height: 2000)).height
    }

    @Test func wrappedLinesAreAsTallAsTheCellsText() {
        let presenter = WorkspacesMetalPresenter()
        var table: [String] = []
        var mismatches = 0
        for size in Self.sizes {
            let type = presenter.type(Self.category(size).rawValue)
            // The Metal side measures with the style's font, as the presenter does (`textHeight(type.body, ...)`): a
            // weight made by size (`bodySemibold`) has no leading, and SwiftUI's semibold body keeps the style's.
            for (name, font, uiFont) in [("title", Font.body.weight(.semibold), type.body),
                                         ("status", Font.subheadline, type.subheadline)] {
                var row = "\(size) \(name) pt=\(uiFont.pointSize) asc=\(uiFont.ascender) desc=\(uiFont.descender) "
                    + "lead=\(uiFont.leading) lh=\(uiFont.lineHeight)"
                for lines in 1...3 {
                    let swiftUI = Self.swiftUIHeight(font, uiFont: uiFont, size: size, lines: lines)
                    let metal = WorkspacesMetalPresenter.textHeight(uiFont, lines: lines, scale: 3)
                    row += " | \(lines): swiftui=\(swiftUI) metal=\(metal)"
                    if abs(swiftUI - metal) > 0.01 { mismatches += 1 }
                }
                table.append(row)
            }
        }
        #expect(mismatches == 0, "\(table.joined(separator: "\n"))")
    }
}
#endif
