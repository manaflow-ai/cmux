public import CmuxNextAgentPane
public import CmuxNextControl
import CmuxNextPageContract

extension CaptureToChat {
    /// `chat.capture.toChat`: runs the system's pick, where the person chooses what to take. Answers
    /// `{session, path, bytes}`, or `{cancelled: true}` for an Esc; a capture that fails is the
    /// `capture_failed` error. A `region` is refused as person-only: a picture with no pick would hand
    /// the caller whatever is on screen, past the person and past the browser's capture mask.
    public func controlMethod() -> ControlMethod {
        let capture = self
        return ControlMethod.async(Self.method) { call in
            try await capture.respond(to: call.params)
        }.withDeadline(.fixed(.seconds(120)))
    }

    /// The method's answer for `params`; a region is refused before anything is taken.
    func respond(to params: [String: JSONValue]) async throws -> JSONValue {
        if let region = params["region"], region != .null { throw ControlError.personOnly() }
        let (outcome, destination) = await runAndReport(.picker)
        switch outcome {
        case .taken(let file, let bytes):
            return ScreenshotToChat.answer(session: destination, file: file, bytes: bytes)
        case .cancelled:
            return ScreenshotToChat.cancelledAnswer
        case .failed(let reason):
            throw ControlError(code: "capture_failed", message: reason)
        }
    }
}
