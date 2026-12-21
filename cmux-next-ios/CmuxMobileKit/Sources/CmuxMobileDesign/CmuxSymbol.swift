// The names are portable (macOS and Linux builds of the kit use them); the images need UIKit, so the imports
// sit under the same condition as the code that uses them.
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// Symbols cmux draws itself, beside SF Symbols. A name in the `cmux.` namespace is a custom
/// symbol in `Symbols/Symbols.xcassets`, which the app target carries (so it lives in the main
/// bundle), and it scales with the font and weight as an SF Symbol does.
public enum CmuxSymbol {
    /// The agent's mark everywhere: buddy, the terminal's block cursor with two eyes cut out (Aziz,
    /// 2026-12-15: it replaces the four-point sparkle). `Symbols/buddy-template.py` draws it.
    public static let agent = "cmux.buddy"

    public static func isCustom(_ name: String) -> Bool { name.hasPrefix("cmux.") }

#if canImport(UIKit)
    /// `name` as a UIKit image: the custom symbol, or the SF Symbol.
    public static func image(_ name: String, configuration: UIImage.Configuration? = nil) -> UIImage? {
        isCustom(name) ? UIImage(named: name, in: .main, with: configuration)
            : UIImage(systemName: name, withConfiguration: configuration)
    }
#endif
}

#if canImport(UIKit)
public extension Image {
    /// `name` as a SwiftUI image: the custom symbol, or the SF Symbol.
    init(symbol name: String) {
        if CmuxSymbol.isCustom(name) { self.init(name, bundle: .main) } else { self.init(systemName: name) }
    }
}
#endif
