import AppKit
public import CmuxNextDesignTokens
import Foundation

extension MobileHostAppearanceProvider {
    /// Reads live theme, design settings, and backdrop state from `scope`, and renders phone wallpaper copies off the main thread.
    @MainActor
    public static func themeScope(_ scope: ThemeScope) -> Self {
        Self(
            readSnapshot: {
                let store = scope.store
                _ = store.backdropRevision.value
                let tokens = store.tokens
                let selection = scope.backdropSelection
                let tint = scope.backdropTintOpacity ?? tokens.wallpaperTintOpacity
                let tuning = scope.appearanceTuning
                let design = DesignSettings.shared
                let picture = selection.flatMap { $0.resolvedImageURL(dark: tokens.isDark) }
                return MobileHostAppearanceSnapshot(
                    input: store.input, tokens: tokens, accentFollowsArt: store.accentFollowsArt,
                    tint: tint, terminal: store.terminalConfigLines,
                    chromeStyle: design.chromeStyle.rawValue, hue: tuning.hue, saturation: tuning.saturation,
                    glassTransparency: tuning.glassTransparency, sidebarSurface: design.sidebarSurface.rawValue,
                    terminalFontFamily: design.effectiveTerminalFontFamily, terminalFontSize: design.terminalFontSize,
                    chatColors: design.homeBubbleColors, groupPalette: design.sidebarSections.groupPalette.rawValue,
                    groupGradient: design.sidebarSections.groupGradient.rawValue,
                    picture: picture, dark: tokens.isDark
                )
            },
            makePhoneCopy: { source, dark, folder in
                BackdropImageStore.phoneCopy(of: source, dark: dark, in: folder)
            }
        )
    }
}

extension WindowDialogHost {
    /// Live dialog presenter backed by `CmuxDialogCenter`, `WindowDrawPolicy`, and `SignInButton`.
    public static let design = Self(
        presentOnWindow: { spec, window, onAnswer in
            guard let nsWindow = window as? NSWindow else { return 0 }
            return CmuxDialogCenter.shared.present(spec, in: .window(nsWindow), completion: onAnswer)
        },
        dismiss: { CmuxDialogCenter.shared.dismiss($0) },
        isOpen: { CmuxDialogCenter.shared.record($0) != nil },
        isAutomationLaunch: { WindowDrawPolicy.isAutomationLaunch($0) },
        signInTitle: { SignInButton.defaultTitle }
    )
}
