import Foundation

/// What the profile's Computer tab needs to show and change who drives. The app builds one per
/// Chief (`AppServices.chiefComputerControlSource`); the view never talks to a transport itself.
@MainActor
public struct HomeChiefComputerControlSource {
    /// The current lease; nil while it is not known yet.
    public var state: () -> HomeChiefComputerControlState?
    /// Calls `onChange` on the main actor whenever the lease changes. Keep the returned token;
    /// dropping it stops the calls.
    public var observe: (_ onChange: @escaping @MainActor () -> Void) -> AnyObject
    public var takeOver: () async throws -> Void
    public var handBack: () async throws -> Void
    /// Sends one input while the person holds control. Nil when input travels only another way (a
    /// Cloud machine's interactive desktop, ``openInteractive``, when no one runs input on the machine).
    public var send: ((HomeChiefComputerInput) async throws -> Void)?
    /// Opens the computer's full interactive desktop (a Cloud machine). Nil for a sandbox.
    public var openInteractive: (() -> Void)?
    /// The person's input reached the computer on its desktop, past ``send``: their hold stays theirs
    /// for its idle time more (a Cloud machine). Nil where the lease's owner sees the input itself.
    public var noteInput: (() -> Void)?

    public init(state: @escaping () -> HomeChiefComputerControlState?,
                observe: @escaping (_ onChange: @escaping @MainActor () -> Void) -> AnyObject,
                takeOver: @escaping () async throws -> Void,
                handBack: @escaping () async throws -> Void,
                send: ((HomeChiefComputerInput) async throws -> Void)? = nil,
                openInteractive: (() -> Void)? = nil,
                noteInput: (() -> Void)? = nil) {
        self.state = state
        self.observe = observe
        self.takeOver = takeOver
        self.handBack = handBack
        self.send = send
        self.openInteractive = openInteractive
        self.noteInput = noteInput
    }
}
