public import Foundation

/// Where a password CSV comes from. Safari / Apple Passwords, 1Password and
/// Bitwarden keep their passwords where cmux does not read them, so cmux shows
/// the steps of each app's own CSV export before the open panel
/// (PASSWORDS-IMPORT-ANY-BROWSER). `other` is a CSV the person already has
/// (Chrome, Edge, Firefox, Proton Pass): straight to the open panel.
public nonisolated enum PasswordCSVSource: String, CaseIterable, Sendable {
    case apple
    case onePassword
    case bitwarden
    case other
}

/// The person's answer on a source's steps sheet.
public nonisolated enum PasswordCSVStepAnswer: Equatable, Sendable {
    case cancel
    /// Open the source app (Apple Passwords) and show the steps again.
    case openApp
    case chooseFile
}

/// The native steps of the guided CSV import. The live presenter shows cmux
/// dialogs and the open panel; tests answer with a script.
@MainActor
public protocol PasswordCSVGuidePresenting {
    /// The source picker; nil when the person cancels.
    func chooseSource() async -> PasswordCSVSource?
    /// The export steps of `source`.
    func showSteps(_ source: PasswordCSVSource) async -> PasswordCSVStepAnswer
    /// Opens the app that exports `source` (Passwords, or Safari before macOS 15).
    func openApp(_ source: PasswordCSVSource)
    /// The CSV open panel; nil when the person cancels.
    func chooseFile(_ source: PasswordCSVSource) async -> URL?
}

/// Guided CSV import, up to the file the person picked. Every step is the
/// person's own answer in a native sheet; nothing here reads a file.
@MainActor
public struct PasswordCSVGuide {
    public let presenter: any PasswordCSVGuidePresenting

    public init(presenter: any PasswordCSVGuidePresenting) {
        self.presenter = presenter
    }

    /// The CSV the person picked, or nil when they cancelled at any step.
    public func run() async -> URL? {
        guard let source = await presenter.chooseSource() else { return nil }
        if source != .other {
            // Each pass waits for the person's answer on the steps sheet; Open Passwords shows it again.
            var answer = await presenter.showSteps(source)
            while answer == .openApp {
                presenter.openApp(source)
                answer = await presenter.showSteps(source)
            }
            guard answer == .chooseFile else { return nil }
        }
        return await presenter.chooseFile(source)
    }
}
