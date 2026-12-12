import AppKit
import SwiftUI

/// Zero-latency interactive composer for rapid iMessage-style burst texting.
/// Uses a bare `NSTextView` with `focusRingType = .none` so Enter sends in 0ms
/// without ever dropping first responder or flickering focus rings.
struct ChiefBurstComposerView: View {
    let store: ChiefThinkingBurstLabStore
    @Environment(\.colorScheme) private var colorScheme

    private var canSend: Bool {
        !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if store.isCoalescing {
                HStack(spacing: 6) {
                    Text(store.coalesceStatusText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("· sending in \(store.coalesceRemainingMs)ms")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
            } else if store.activeTrace != nil {
                HStack(spacing: 6) {
                    Text(composerLiveHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
            }

            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .leading) {
                    if store.composerText.isEmpty {
                        Text("Message Chief — press Enter rapidly to test burst texting…")
                            .font(.system(size: 13.5))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 4)
                            .allowsHitTesting(false)
                    }
                    BurstNSTextViewField(
                        text: Binding(
                            get: { store.composerText },
                            set: { store.composerTextDidChange($0) }
                        ),
                        onSubmit: {
                            _ = store.sendDraft()
                        }
                    )
                    .frame(minHeight: 22, maxHeight: 74)
                }
                .padding(.leading, 12)
                .padding(.vertical, 8)

                Button {
                    _ = store.sendDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(canSend ? .white : .secondary)
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .fill(canSend ? LabPalette.iMessageBlue : Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                        )
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()
                .disabled(!canSend)
                .padding(.trailing, 6)
                .padding(.bottom, 5)
                .accessibilityLabel("Send message")
            }
            .chiefLiquidGlass(cornerRadius: 20, interactive: true)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    private var composerLiveHint: String {
        switch store.burstMode {
        case .typingAwareCoalesce:
            "Chief is running — sending another message folds it into the active turn."
        case .instantStartMidTurnSteer:
            "Mid-Turn Steer active — keep texting; follow-ups fold into this reply cleanly."
        case .immediateReplan:
            "Immediate Replan active — sending another message pivots Chief at the next tool boundary."
        }
    }
}

/// Native `NSTextView` wrapper that never flashes a focus ring and stays focused across rapid Enter sends.
private struct BurstNSTextViewField: NSViewRepresentable {
    @Binding var text: String
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.focusRingType = .none

        let textView = BurstInputTextView()
        textView.delegate = context.coordinator
        textView.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.submit()
        }
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 4
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel("Message Chief")

        scrollView.documentView = textView
        context.coordinator.textView = textView

        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
        }
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = nsView.documentView as? BurstInputTextView else { return }
        if textView.string != text {
            textView.string = text
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: BurstNSTextViewField
        weak var textView: BurstInputTextView?

        init(parent: BurstNSTextViewField) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            if parent.text != tv.string {
                parent.text = tv.string
            }
        }

        func submit() {
            parent.onSubmit()
            if let tv = textView {
                tv.string = ""
                if tv.window?.firstResponder !== tv {
                    tv.window?.makeFirstResponder(tv)
                }
            }
        }
    }
}

private final class BurstInputTextView: NSTextView {
    var onSubmit: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isReturn && !flags.contains(.shift) && !flags.contains(.option) {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }
}
