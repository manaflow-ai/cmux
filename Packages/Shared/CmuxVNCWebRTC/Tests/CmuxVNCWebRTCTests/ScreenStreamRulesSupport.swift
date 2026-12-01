@testable import CmuxVNCWebRTC
import Foundation

/// The host's reading of viewer messages comes from cmux-rd-screen's rules
/// (`screen_stream_input_read`); these tests ask the built library
/// (`CMUX_RD_SCREEN_DYLIB`, cmux-tui's target/release/libcmux_rd_screen_ffi.dylib).
enum StreamRules {
    static let available = ProcessInfo.processInfo.environment["CMUX_RD_SCREEN_DYLIB"] != nil
    static var rules: ScreenRules { ScreenRules.bundled }

    /// What the host does with `input` from a viewer of a `viewOnly` session, through the rules.
    static func deliver(_ input: ScreenInput, to backend: any ScreenBackend, viewOnly: Bool) {
        guard let data = try? JSONEncoder().encode(input),
              let reading = ScreenStreamHost.read(data, viewOnly: viewOnly, backendCapabilities: backend.inputCapabilities,
                                                  rules: rules) else { return }
        ScreenStreamHost.deliver(reading, to: backend)
    }

    static func reading(_ input: ScreenInput, viewOnly: Bool = false) -> ScreenStreamHost.InputReading? {
        guard let data = try? JSONEncoder().encode(input) else { return nil }
        return ScreenStreamHost.read(data, viewOnly: viewOnly, backendCapabilities: [], rules: rules)
    }
}
