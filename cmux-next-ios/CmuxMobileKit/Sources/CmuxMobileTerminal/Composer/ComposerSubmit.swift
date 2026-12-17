import Foundation

/// How the composer's Send reaches the program (Codex QA F1). The draft goes
/// as one paste (bracketed when the program turned bracketed paste on, as
/// Codex, zsh and vim do), and Return goes as its own keystroke after the
/// paste was written. Sent back to back as typed text plus Enter, Codex's
/// paste-burst detection took the Enter for a newline inside the burst: the
/// prompt stayed a draft until a second, empty Send. Portable, unit tested.
public struct ComposerSubmit: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// The whole draft, one paste (several lines stay one paste).
        case paste(String)
        /// The draft as typed keys (a one-line draft for a full-screen app).
        case type(String)
        /// Return, as a separate write once the paste is out.
        case enter
    }

    /// Time between the paste and its Return: the paste leaves in its own
    /// write and a program reading in bursts sees Return after it, not in it.
    public static let enterDelay: Duration = .milliseconds(60)
    /// Time between typed text and its Return: past the window in which an
    /// agent's paste-burst detection (Codex: about 120 ms after a burst of
    /// unbracketed characters) takes Return for a newline (Codex QA F1),
    /// should one run on the alternate screen.
    public static let typedEnterDelay: Duration = .milliseconds(250)

    /// The wait before Return: after a paste, after typed text, or none.
    public var enterWait: Duration? {
        switch steps.first {
        case .paste: Self.enterDelay
        case .type: Self.typedEnterDelay
        case .enter, nil: nil
        }
    }

    public let steps: [Step]

    /// `fullScreenApp`: the program is on the alternate screen (vim, less,
    /// htop). A one-line draft is typed there: vim takes a bracketed paste
    /// as text even in normal mode, so `:q` was inserted, not run.
    public init(text: String, pressReturn: Bool, fullScreenApp: Bool = false) {
        var steps: [Step] = []
        if !text.isEmpty {
            steps.append(fullScreenApp && !text.contains(where: \.isNewline) ? .type(text) : .paste(text))
        }
        if pressReturn { steps.append(.enter) }
        self.steps = steps
    }

    /// Send with attachments (Codex QA F1 re-check): the uploaded files' Mac
    /// paths, shell-quoted, then the draft's text, as one paste; Return
    /// follows when the draft had text (the prompt is meant to run, as for a
    /// text-only Send). Paths alone are inserted for the person to finish.
    public init(attachmentPaths paths: [String], text: String, pressReturn: Bool = true) {
        let quoted = paths.map(Self.shellQuoted).joined(separator: " ")
        let line = text.isEmpty ? quoted + " " : quoted + " " + text
        self.init(text: line, pressReturn: pressReturn && !text.isEmpty)
    }

    /// A path as one shell word: bare when it has only safe characters, else single-quoted.
    public static func shellQuoted(_ path: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+,:@%")
        if !path.isEmpty, path.unicodeScalars.allSatisfy({ safe.contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Whether Return waits (it follows a paste or typed text: `enterWait`).
    public var delaysEnter: Bool { enterWait != nil }
}

/// What the composer's send circle does now (SPEC 10.2): text plus Return with a draft or
/// attachments; with nothing typed over a full-screen app (a coding agent's permission menu,
/// "Press Enter to continue", a pager) a bare Return, shown as Return; nothing at a shell prompt,
/// where a stray tap would stack blank prompts and the key row's ⏎ is the bare Return (classic
/// parity, `verify/composer-classic-parity.md`). Portable, unit tested.
public enum ComposerSendAction: Equatable, Sendable {
    case send
    case bareReturn
    case none

    public init(draft: String, attachments: Int, fullScreenApp: Bool) {
        if !draft.isEmpty || attachments > 0 {
            self = .send
        } else {
            self = fullScreenApp ? .bareReturn : .none
        }
    }

    public var isEnabled: Bool { self != .none }
}

/// How the composer's send circle looks and reads. While attachments upload it is the send arrow
/// in the disabled look a circle with nothing to send has (the plain fill, the dimmed glyph): the
/// chips' rings show the progress, and nothing in the circle changes when the last one lands but
/// its fill and ink (Aziz, 2026-12-15: "instead of a spinner a disabled state ui is used for the
/// send button"). A failed or cancelled upload holds it the same way. Portable, unit tested.
public struct ComposerSendLook: Equatable, Sendable {
    public enum Glyph: Equatable, Sendable { case send, bareReturn, failed }
    public enum Fill: Equatable, Sendable { case accent, plain, failed }
    public enum Label: Equatable, Sendable { case send, bareReturn, sendFailed }
    /// What VoiceOver adds: why Send waits.
    public enum Wait: Equatable, Sendable { case none, uploading, uploadFailed }

    public var glyph: Glyph
    public var fill: Fill
    public var isEnabled: Bool
    public var label: Label
    public var wait: Wait

    /// - Parameters:
    ///   - waiting: some attachment is not on the Mac yet (uploading, failed or cancelled).
    ///   - uploading: some attachment is still on its way.
    ///   - failed: the last send with attachments failed.
    public init(action: ComposerSendAction, waiting: Bool, uploading: Bool, failed: Bool) {
        isEnabled = action.isEnabled && !waiting
        glyph = failed ? .failed : action == .bareReturn ? .bareReturn : .send
        fill = failed ? .failed : isEnabled ? .accent : .plain
        label = failed ? .sendFailed : action == .bareReturn ? .bareReturn : .send
        wait = !waiting ? .none : uploading ? .uploading : .uploadFailed
    }
}
