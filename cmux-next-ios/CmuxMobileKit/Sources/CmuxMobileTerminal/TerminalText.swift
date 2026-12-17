import Foundation

/// The bundle that carries this module's string catalog, for tests that read its translations.
enum TerminalText {
    static var bundle: Bundle { .module }
}
