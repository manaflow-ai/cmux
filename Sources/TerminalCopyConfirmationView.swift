import AppKit
import CmuxFoundation
import CmuxSettings
import CmuxTerminal
import CmuxTerminalCore
import SwiftUI

@MainActor
extension GhosttySurfaceScrollView {
    /// Writes a libghostty clipboard request, then shows the copy confirmation
    /// if it was a copy-on-select copy to the standard clipboard.
    nonisolated static func writeClipboard(
        _ representations: [TerminalClipboardRepresentation],
        to location: ghostty_clipboard_e,
        from callbackContext: GhosttySurfaceCallbackContext
    ) {
        GhosttyApp.terminalPasteboard.writeRepresentations(representations, to: location)
        // Copy-on-select is the only write made inside a pointer dispatch,
        // and AppKit delivers pointer events on the main thread.
        guard location == GHOSTTY_CLIPBOARD_STANDARD,
              callbackContext.hasPointerSelectionCopyIntent else { return }
        MainActor.assumeIsolated {
            guard TerminalCatalogSection().showCopyConfirmation.value(in: .standard) else { return }
            let characterCount = representations.copiedCharacterCount
            // An all-empty write is dropped, so nothing was copied.
            guard characterCount > 0 else { return }
            (callbackContext.terminalSurface?.paneHost as? GhosttySurfaceScrollView)?
                .showCopyConfirmation(characterCount: characterCount)
        }
    }

    func showCopyConfirmation(characterCount: Int) {
        guard TerminalCatalogSection().showCopyConfirmation.value(in: .standard) else { return }
        let confirmationView = subviews.lazy
            .compactMap { $0 as? TerminalCopyConfirmationView }
            .first ?? installCopyConfirmationView()
        confirmationView.frame = sessionContentFrame
        confirmationView.show(characterCount: characterCount)
    }

    // Created on first use, so panes that never copy on select pay nothing.
    private func installCopyConfirmationView() -> TerminalCopyConfirmationView {
        let confirmationView = TerminalCopyConfirmationView(frame: sessionContentFrame)
        confirmationView.autoresizingMask = [.width, .height]
        addSubview(confirmationView)
        return confirmationView
    }
}

/// Shows "Copied N characters" at the bottom center of a terminal pane.
@MainActor
final class TerminalCopyConfirmationView: NSView {
    private static let bottomInset: CGFloat = 12
    private static let visibleDuration: Duration = .milliseconds(1200)
    private static let fadeInDuration: TimeInterval = 0.12
    private static let fadeOutDuration: TimeInterval = 0.3

    private let hostingView = NSHostingView(rootView: CopyConfirmationCapsule(accent: .accentColor, characterCount: 0))
    private var hideTask: Task<Void, Never>?

    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.alphaValue = 0
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.centerXAnchor.constraint(equalTo: centerXAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.bottomInset),
            hostingView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            hostingView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])
        hostingView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    deinit {
        hideTask?.cancel()
    }

    /// Shows the capsule, restarting its timer if it is already visible.
    func show(characterCount: Int) {
        let isDark = SidebarAppearanceColorResolver().currentColorScheme() == .dark
        hostingView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        let capsule = CopyConfirmationCapsule(accent: Self.accent(), characterCount: characterCount)
        hostingView.rootView = capsule
        isHidden = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeInDuration
            hostingView.animator().alphaValue = 1
        }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: capsule.title,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )

        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.visibleDuration)
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private func hide() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeOutDuration
            hostingView.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // A copy during the fade restarted the capsule; keep it.
                guard let self, self.hostingView.alphaValue == 0 else { return }
                self.isHidden = true
            }
        }
    }

    private static func accent() -> Color {
        (AppDelegate.shared?.accentColor ?? CmuxAccentColor()).color
    }
}

private struct CopyConfirmationCapsule: View {
    let accent: Color
    let characterCount: Int

    var title: String {
        String(
            localized: "terminal.copyConfirmation.characters",
            defaultValue: "Copied \(characterCount) characters"
        )
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(accent)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .accessibilityHidden(true)
    }
}
