public import CmuxNextCompat

extension DictationMicrophoneClaims: TerminalDictationMicrophoneClaiming {}

extension DictationSession: TerminalDictationSessionControlling {
    public var isStartable: Bool { phase.isStartable }

    public func setTerminalStateChangeHandler(_ handler: (@MainActor (_ isStartable: Bool) -> Void)?) {
        guard let handler else {
            onUpdate = nil
            return
        }
        onUpdate = { update in handler(update.phase.isStartable) }
    }

    public static func defaultTerminalSession() -> DictationSession {
        #if DEBUG
        if let recorded = DictationSession.recorded() { return recorded }
        #endif
        return DictationSession()
    }
}
