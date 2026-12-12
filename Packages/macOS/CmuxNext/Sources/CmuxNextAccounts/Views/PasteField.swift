import CmuxNextCodeRouter
import CmuxNextDesign
import SwiftUI
import CmuxNextCompat

/// The inline paste field for a key. A secure field: the value is never
/// shown, logged or kept after the action. Keys go to the Keychain.
struct PasteField: View {
    let model: AccountsModel
    let provider: AIProvider
    let palette: AccountsPalette
    @State private var secret = ""
    @State private var error: String?

    var body: some View {
        let _ = LiveCodeTick.observe()
        VStack(alignment: .leading, spacing: Metrics.space3) {
            Text(AccountsStrings.pasteKeyTitle(provider.displayName))
                .font(palette.emphasized)
            Text(AccountsStrings.pasteKeyBody)
                .font(palette.caption).foregroundStyle(palette.secondary).fixedSize(horizontal: false, vertical: true)
            ThemedField(text: $secret, placeholder: AccountsStrings.pastePlaceholder, secure: true,
                        identifier: "cmux.accounts.paste.\(provider.rawValue)")
            if let error { Text(error).font(palette.caption).foregroundStyle(palette.danger) }
            HStack(spacing: Metrics.space3) {
                if provider.acceptsPastedKey {
                    Button(AccountsStrings.saveToKeychain) {
                        error = model.saveKey(secret, for: provider)
                        if error == nil { close() }
                    }
                    .disabled(secret.isEmpty)
                }
                Spacer(minLength: 0)
                Button(AccountsStrings.cancel) { close() }
            }
            .buttonStyle(AccountsButtonStyle(palette: palette))
        }
        .padding(Metrics.space4)
        .background(palette.hover, in: RoundedRectangle(cornerRadius: Metrics.itemCornerRadius, style: .continuous))
    }

    private func close() {
        secret = ""
        error = nil
        model.pasteTarget = nil
    }
}
