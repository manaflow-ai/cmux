public import CmuxRemoteLayerWire

/// A JSON value: what cmux's control methods take as parameters and return (``RemoteLayerCmux/call(_:_:)``), each event
/// of ``RemoteLayerCmux/events(_:)``, and each value a helper saves (``RemoteLayerStorage``).
public typealias CmuxJSON = RemoteLayerJSON

/// Why a call into cmux failed (``RemoteLayerCmux``). `code` is stable and meant for code; `message` is for a person.
///
/// Codes cmux uses for helpers:
/// - `helper_access`: the app's access level is too low for this (the message names the level needed), or it has none.
/// - `person_only`: only the person may do this, at any level (answering consent cards, adding helpers or widening
///   access, credentials, other helpers' content).
/// - `unavailable`: this cmux has no such service for helpers (an older cmux), or it could not be reached.
///
/// The SDK adds `closed` (cmux ended an event stream) and `failed` (the command line exited non-zero without a code).
/// Any other code is the control method's own, passed through unchanged.
public struct CmuxError: Error, Sendable, Equatable, CustomStringConvertible {
    public var code: String
    public var message: String
    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code): \(message)" }
}
