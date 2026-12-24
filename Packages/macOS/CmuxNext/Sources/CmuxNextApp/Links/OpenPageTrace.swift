import Foundation

/// THROWAWAY: traces one open's path to stderr. Never merge.
@MainActor enum OpenPageTrace {
    static var sink: ((String) -> Void)?
    static func note(_ text: @autoclosure () -> String) {
        guard let sink else { return }
        sink(text())
    }
}
