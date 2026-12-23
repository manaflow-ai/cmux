import Foundation

/// The helper's refusal inside the text the app's daemon call throws. `DaemonError.command` reads
/// "remote-host-call failed: <code>: <message> [<transport code>]": its "failed: " is the call's, never the helper's
/// `failed` code, so ``BluetoothHostError/parse(_:)`` and ``MirroringHostError/parse(_:)`` read the body only.
/// (2026-12-12: "remote-host-call failed: unavailable: cmux couldn't start Computer Use. ..." read as the helper's
/// `failed`, and readiness said the Mac's Bluetooth can't be a keyboard instead of the helper being off.)
enum HostRefusalText {
    static let callWrapper = "remote-host-call failed: "

    static func body(_ text: String) -> String {
        guard text.hasPrefix(callWrapper) else { return text }
        var body = Substring(text.dropFirst(callWrapper.count))
        if body.hasSuffix("]"), let open = body.range(of: " [", options: .backwards) {
            body = body[..<open.lowerBound]
        }
        return String(body)
    }
}
