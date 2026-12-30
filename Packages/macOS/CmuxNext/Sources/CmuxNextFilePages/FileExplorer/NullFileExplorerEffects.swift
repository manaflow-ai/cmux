public import Foundation

/// Effects that do nothing: a view made after the App's services went away, or one with no effects given.
@MainActor
public final class NullFileExplorerEffects: FileExplorerEffects {
    public init() {}
    public func openInCmux(_ file: URL, at position: FilePosition?) -> Bool { false }
    public func openAsText(_ file: URL) -> Bool { false }
    public func openInDefaultApp(_ item: URL) {}
    public func revealInFinder(_ item: URL) {}
    public func copy(_ text: String) {}
    public func open(_ item: URL, withApp app: String) async throws {}
}
