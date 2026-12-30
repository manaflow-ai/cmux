/// Shared microphone claim contract so `CmuxNextTerminal` does not import `CmuxNextDictation`.
@MainActor
public protocol TerminalDictationMicrophoneClaiming: AnyObject {
    func claim(_ owner: AnyObject, stop: @escaping @MainActor () -> Void)
    func release(_ owner: AnyObject)
}

/// Narrow dictation session contract driven by `TerminalDictation`.
@MainActor
public protocol TerminalDictationSessionControlling: AnyObject {
    var isStartable: Bool { get }
    var volatileText: String { get }
    var onFinalText: ((String) -> Void)? { get set }
    func setTerminalStateChangeHandler(_ handler: (@MainActor (_ isStartable: Bool) -> Void)?)
    func start()
    func stop()
    func cancel()
}
