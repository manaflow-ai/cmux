#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// The find bar (Find…, Cmd-F), in the composer's place in the dock until it is closed: a close
/// button, the query's field with the count of matches ("2 of 5"), and Previous and Next. It is
/// the composer's row while Find is on, so it sits where the composer sits, on the keyboard or,
/// with the keyboard lowered, at the bottom of the page (`TerminalFindController`).
struct TerminalFindRow: View {
    @Bindable var model: TerminalModel

    var body: some View {
        cmuxMobileGlassContainer(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.hideFind()
                } label: {
                    ComposerCircleLabel(systemImage: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide Find Bar")
                .accessibilityIdentifier("terminal.find.close")

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TerminalFindField(text: Binding(get: { model.findQuery }, set: { query in
                                          guard query != model.findQuery else { return }
                                          model.findQuery = query
                                          model.controller?.findQueryChanged(query)
                                      }), focusRequest: model.findFocusRequest, focusesOnOpening: model.findTakesKeyboard,
                                      onFocusChange: { focused in
                                          model.findFocused = focused
                                          model.controller?.inputFocusChanged()
                                      },
                                      onReturn: { model.findStep(forward: true) },
                                      onEscape: { model.hideFind() })
                        .frame(height: TerminalDockMetrics.control)
                    if !model.findQuery.isEmpty {
                        count
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityIdentifier("terminal.find.count")
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 14)
                .frame(height: TerminalDockMetrics.control)
                .glassSurface(in: .rect(cornerRadius: TerminalDockMetrics.fieldCornerRadius, style: .continuous))

                HStack(spacing: 0) {
                    step("chevron.up", "Find Previous", id: "terminal.find.previous") { model.findStep(forward: false) }
                    step("chevron.down", "Find Next", id: "terminal.find.next") { model.findStep(forward: true) }
                }
                .glassSurface(in: .capsule)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal.find")
    }

    @ViewBuilder private var count: some View {
        if let selected = model.findSelected, model.findCount > 0 {
            Text("\(selected + 1) of \(model.findCount)")
        } else {
            Text("No Results")
        }
    }

    private func step(_ systemImage: String, _ label: LocalizedStringKey, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.78))
                .frame(width: TerminalDockMetrics.control, height: TerminalDockMetrics.control)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(model.findCount == 0)
        .opacity(model.findCount == 0 ? 0.4 : 1)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

/// The find bar's field: one line, a Search key that steps to the next match and keeps the
/// keyboard, Escape to close.
private struct TerminalFindField: UIViewRepresentable {
    @Binding var text: String
    var focusRequest: Int
    /// The bar takes the keyboard as it opens; opened by voice with its words, it does not.
    var focusesOnOpening = true
    var onFocusChange: (Bool) -> Void
    var onReturn: () -> Void
    var onEscape: () -> Void

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.delegate = context.coordinator
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.placeholder = String(localized: "Find")
        field.returnKeyType = .search
        // As the terminal's and the composer's: the keyboard does not turn light under the bar.
        field.keyboardAppearance = .dark
        field.enablesReturnKeyAutomatically = false
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.clearButtonMode = .never
        field.text = text
        field.accessibilityIdentifier = "terminal.find.field"
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.edited(_:)), for: .editingChanged)
        field.onEscape = { [coordinator = context.coordinator] in coordinator.parent.onEscape() }
        context.coordinator.focusRequest = focusRequest
        // The bar just took the composer's place: its field takes the keyboard once in a window.
        field.focusWhenInWindow = focusesOnOpening
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            if field.window != nil { field.becomeFirstResponder() } else { field.focusWhenInWindow = true }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: TerminalFindField
        var focusRequest = 0

        init(_ parent: TerminalFindField) { self.parent = parent }

        @objc func edited(_ field: UITextField) {
            parent.text = field.text ?? ""
        }

        func textFieldDidBeginEditing(_ textField: UITextField) { parent.onFocusChange(true) }
        func textFieldDidEndEditing(_ textField: UITextField) { parent.onFocusChange(false) }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onReturn()
            return false
        }
    }

    final class Field: UITextField {
        var onEscape: () -> Void = {}
        var focusWhenInWindow = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, focusWhenInWindow else { return }
            focusWhenInWindow = false
            becomeFirstResponder()
        }

        override var keyCommands: [UIKeyCommand]? {
            [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))]
        }

        @objc private func escape() { onEscape() }
    }
}
#endif
