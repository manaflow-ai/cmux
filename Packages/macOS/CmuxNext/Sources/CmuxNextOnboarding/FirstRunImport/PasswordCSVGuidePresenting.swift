import AppKit
import CmuxNextCompat
import CmuxNextDesign
package import Foundation
import UniformTypeIdentifiers

/// The live steps: cmux dialogs in the key window, then the open panel.
@MainActor
package struct LivePasswordCSVGuidePresenter: PasswordCSVGuidePresenting {
    private let strings: PasswordCSVGuideStrings
    private let prompt: String

    package init(bundle: Bundle, prompt: String) {
        strings = PasswordCSVGuideStrings(bundle: bundle)
        self.prompt = prompt
    }

    private static let sourceField = "source"

    private var scope: CmuxDialogScope { (NSApp.keyWindow ?? NSApp.mainWindow).map { .window($0) } ?? .app }

    package func chooseSource() async -> PasswordCSVSource? {
        let options = PasswordCSVSource.allCases.map { CmuxDialogOption(label: strings.name($0), value: $0.rawValue) }
        let spec = CmuxDialogSpec(usesTransientMaterial: true,
            title: strings.sourceTitle, lines: [strings.sourceMessage],
            fields: [.choice(id: Self.sourceField, label: strings.sourceLabel, options: options,
                             selected: PasswordCSVSource.apple.rawValue)],
            buttons: [CmuxDialogButton(id: "cancel", title: strings.cancel, role: .cancel),
                      CmuxDialogButton(id: "continue", title: strings.continueTitle, role: .default)],
            identifier: "cmux.dialog.passwordCSV.source")
        let answer = await CmuxDialogCenter.shared.present(spec, in: scope)
        guard answer.button == "continue", !answer.isDismissal else { return nil }
        return answer.values[Self.sourceField]?.text.flatMap(PasswordCSVSource.init(rawValue:))
    }

    package func showSteps(_ source: PasswordCSVSource) async -> PasswordCSVStepAnswer {
        var buttons = [CmuxDialogButton(id: "cancel", title: strings.cancel, role: .cancel)]
        if source == .apple { buttons.append(CmuxDialogButton(id: "open", title: strings.openPasswords, role: .normal)) }
        buttons.append(CmuxDialogButton(id: "choose", title: strings.chooseFile, role: .default))
        let spec = CmuxDialogSpec(usesTransientMaterial: true, title: strings.stepsTitle(source), lines: strings.steps(source),
                                  buttons: buttons, identifier: "cmux.dialog.passwordCSV.steps")
        let answer = await CmuxDialogCenter.shared.present(spec, in: scope)
        switch answer.isDismissal ? "cancel" : answer.button {
        case "open": return .openApp
        case "choose": return .chooseFile
        default: return .cancel
        }
    }

    /// The Passwords app (macOS 15 and later), else Safari, which exports passwords on older macOS.
    package func openApp(_ source: PasswordCSVSource) {
        guard source == .apple else { return }
        let app = ["com.apple.Passwords", "com.apple.Safari"].lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
        guard let app else { return }
        NSWorkspace.shared.openApplicationInBackground(at: app)
    }

    package func chooseFile(_ source: PasswordCSVSource) async -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.allowsMultipleSelection = false
        panel.message = prompt
        return await withCheckedContinuation { continuation in
            panel.beginForCmux { continuation.resume(returning: $0) }
        }
    }
}
