#if canImport(UIKit)
import SwiftUI
import UIKit

/// A tab's or menu item's symbol: an SF Symbol, or a symbol the host app draws itself. A name in
/// the `cmux.` namespace (`cmux.buddy`, the agent's mark) is a custom symbol in the app's own asset
/// catalog, and scales with the font and weight as an SF Symbol does.
enum TabsKitSymbol {
    static func isCustom(_ name: String) -> Bool { name.hasPrefix("cmux.") }

    static func image(_ name: String, configuration: UIImage.Configuration? = nil) -> UIImage? {
        isCustom(name) ? UIImage(named: name, in: .main, with: configuration)
            : UIImage(systemName: name, withConfiguration: configuration)
    }
}

extension Image {
    init(tabsSymbol name: String) {
        if TabsKitSymbol.isCustom(name) { self.init(name, bundle: .main) } else { self.init(systemName: name) }
    }
}
#endif
