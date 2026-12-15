#if os(iOS) && DEBUG
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// ``CodeBoxes`` on their own (DEBUG), for `CodePasteUITests` and
/// screenshots: `-cmux-mobile-code-boxes pairing` is the Mac pairing layout
/// (4 + 4 boxes, 42 x 52, SPEC 5.6), `email` the six email boxes; each with the
/// ``CodePasteButton`` under them. `-cmux-mobile-gallery-appearance light|dark`
/// picks the look. The app has no pairing code screen today; this keeps the
/// layout's typing and paste covered.
public struct CodeBoxesLabRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-code-boxes")
    }

    private let isPairing: Bool
    private let scheme: ColorScheme?
    @State private var code = ""

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        }
        isPairing = value("-cmux-mobile-code-boxes") != "email"
        if let clip = value("-cmux-mobile-code-boxes-clipboard") { UIPasteboard.general.string = clip }
        let look = value("-cmux-mobile-gallery-appearance")
        scheme = look == "dark" ? .dark : look == "light" ? .light : nil
    }

    private var groups: [Int] { isPairing ? [4, 4] : [6] }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: isPairing ? "Pair manually" : "Check your email")
                        .font(theme.type.sheetTitle)
                        .foregroundStyle(theme.colors.label)
                    Text(verbatim: isPairing ? "Enter the code shown on your Mac." : "Enter the code we sent to you.")
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                        .padding(.top, 6)
                    CodeBoxes(text: $code, groups: groups, characters: .alphanumeric,
                              // Smaller than 5.6's 42 x 52, so 4 + 4 boxes fit a 402 pt phone inside the side margins.
                              boxSize: isPairing ? CGSize(width: 34, height: 46) : theme.metrics.codeBoxSize)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                    ForEach(0..<5, id: \.self) { v in
                        HStack {
                            Text(verbatim: ["glass", "glass + label tint", "glassProminent + fill", "glass + fill tint", "fill + glassEffect"][v])
                                .font(theme.type.meta).foregroundStyle(theme.colors.label2)
                            Spacer()
                            CodePasteButton(text: $code, groups: groups, characters: .alphanumeric, variant: v)
                        }
                        .padding(.top, 14)
                    }
                    // What the boxes hold, for the tests to read.
                    Text(verbatim: code.isEmpty ? "-" : code)
                        .font(theme.type.meta)
                        .foregroundStyle(theme.colors.label3)
                        .accessibilityIdentifier("codeBoxesLab.code")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 20)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, theme.metrics.sideMargin)
                .padding(.top, 8)
            }
            .navigationTitle(Text(verbatim: "Code Boxes"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(scheme)
    }
}
#endif
