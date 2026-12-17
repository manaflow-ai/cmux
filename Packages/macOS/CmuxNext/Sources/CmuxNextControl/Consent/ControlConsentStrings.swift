import Foundation

// The sensitive tier's words: the card's (the app draws it) and the refusals a caller reads. Keys live in this
// module's Localizable.xcstrings; program names, paths and method names are format arguments, never translated.

extension ControlSensitiveUse {
    /// The card's question for `program`; `request` names a method no tier lists (``unreviewed``).
    public func title(program: String, request: String) -> String {
        switch self {
        case .terminalCommands:
            ControlStrings.format("control.consent.title.terminalCommands", "Allow %@ to run commands in your cmux terminals?", program)
        case .browserPages:
            ControlStrings.format("control.consent.title.browserPages", "Allow %@ to read and script your browser pages?", program)
        case .browserCookies:
            ControlStrings.format("control.consent.title.browserCookies", "Allow %@ to read your browser's cookies and site data?", program)
        case .localFiles:
            ControlStrings.format("control.consent.title.localFiles", "Allow %@ to have cmux read files on this Mac?", program)
        case .accountSignIn:
            ControlStrings.format("control.consent.title.accountSignIn", "Allow %@ to use your cmux account sign-in?", program)
        case .cloudKeys:
            ControlStrings.format("control.consent.title.cloudKeys", "Allow %@ to make keys for your cmux Cloud account?", program)
        case .secrets:
            ControlStrings.format("control.consent.title.secrets", "Allow %@ to send secrets from your Keychain?", program)
        case .microphone:
            ControlStrings.format("control.consent.title.microphone", "Allow %@ to turn on the microphone?", program)
        case .unreviewed:
            ControlStrings.format("control.consent.title.unreviewed", "Allow %1$@ to use %2$@?", program, request)
        }
    }
}

extension ControlConsentQuestion {
    /// Who signed the program.
    public var signerLine: String {
        guard let signature = program.signature else { return "" }
        if let team = signature.teamID {
            return ControlStrings.format("control.consent.signedBy", "Signed by %1$@ (team %2$@).", signature.developer ?? team, team)
        }
        if signature.isApple { return ControlStrings.text("control.consent.signedByApple", "Part of macOS, signed by Apple.") }
        return ControlStrings.text("control.consent.builtHere", "Signed on this Mac, not by a developer: your answer covers this build only.")
    }

    /// Where it runs.
    public var originLine: String {
        program.insideCmux ? ControlStrings.text("control.consent.fromTerminal", "It runs in a cmux terminal.")
            : ControlStrings.text("control.consent.fromOutside", "It runs outside cmux.")
    }

    /// For a program that runs scripts: what allowing it covers.
    public var interpreterLine: String? {
        guard program.isInterpreter else { return nil }
        return ControlStrings.format("control.consent.interpreter",
                                     "%@ runs scripts and commands: allowing it allows every one it runs, not only this one.", program.name)
    }

    public static var rememberedLine: String {
        ControlStrings.text("control.consent.remembered", "cmux remembers your answer for this program. Review or take it back with cmux app access.")
    }

    public static var programLabel: String { ControlStrings.text("control.consent.label.program", "Program") }
    public static var runningLabel: String { ControlStrings.text("control.consent.label.running", "Running") }
    public static var requestLabel: String { ControlStrings.text("control.consent.label.request", "Asked for") }
    public static var allowTitle: String { ControlStrings.text("control.consent.allow", "Allow") }
    public static var dontAllowTitle: String { ControlStrings.text("control.consent.dontAllow", "Don't Allow") }
}

extension ControlConsentGate {
    static func declinedMessage(_ program: String, _ asked: String) -> String {
        ControlStrings.format("control.consent.declined", "The person did not allow %1$@ to use %2$@.", program, asked)
    }

    static func declinedRecentlyMessage(_ program: String, _ asked: String) -> String {
        ControlStrings.format("control.consent.declinedRecently",
                              "The person declined %1$@ for %2$@ less than 2 minutes ago; cmux did not ask again.", program, asked)
    }

    static func timedOutMessage(_ program: String, _ asked: String) -> String {
        ControlStrings.format("control.consent.timedOut", "The person did not answer cmux's question about %1$@ using %2$@.", program, asked)
    }

    static func notReadyMessage(_ program: String, _ asked: String) -> String {
        ControlStrings.format("control.consent.notReady",
                              "cmux is still starting and cannot ask the person about %1$@ using %2$@ yet; try again in a moment.",
                              program, asked)
    }

    static func unsignedMessage(_ program: String, _ asked: String) -> String {
        ControlStrings.format("control.consent.unsigned",
                              "%1$@ has no valid code signature, so cmux cannot ask the person to allow it to use %2$@. Use a signed program, or sign this one (codesign -s - PATH).",
                              program, asked)
    }

    static func unidentifiedMessage(_ asked: String) -> String {
        ControlStrings.format("control.consent.unidentified",
                              "cmux could not tell which program asked for %@, so it did not ask the person. Run it from a program that waits for its answer.",
                              asked)
    }

    static func terminalCommandMessage(_ asked: String) -> String {
        ControlStrings.format("control.consent.terminalCommand",
                              "%@ needs the person's OK for the program that asks, and a cmux command run as a terminal's own command has no such program. Run it from the terminal's shell.",
                              asked)
    }
}

extension ControlRealCaller {
    /// Who asked, as the kernel shows it and never as a request claims: "claude, from a cmux terminal",
    /// "python3 sync.py", "Script Editor". Nil when no program asked (``terminalCommand``, ``unidentified``); cmux's own
    /// code is named by its signature's identifier.
    public var label: String? {
        switch self {
        case .ownCode(let name): name
        case .program(let program) where program.insideCmux:
            ControlStrings.format("control.caller.fromTerminal", "%@, from a cmux terminal", program.shortName)
        case .program(let program): program.shortName
        case .terminalCommand, .unidentified: nil
        }
    }
}

extension ControlCallerProgram {
    /// Its name, with the file an interpreter runs: "python3 sync.py".
    public var shortName: String {
        guard isInterpreter, let script, !script.isEmpty, !script.contains(where: \.isWhitespace) else { return name }
        return name + " " + (script as NSString).lastPathComponent
    }
}

extension ControlConsentGate {
    /// The name a card or banner shows for who sent a request that asks the person something (`keys.request`,
    /// `permissions.request`): a socket request's is the program the kernel shows behind it, never the name the request
    /// gives (`claimed`); cmux's own code and the app itself keep theirs. Nil when no program can be named.
    public func askerName(_ connection: ControlConnectionID, claimed: String?) -> String? {
        guard connection != .inProcess else { return claimed }
        switch caller(connection) {
        case .ownCode(let name)?: return claimed ?? name
        case let found?: return found.label
        case nil: return nil
        }
    }

    /// ``askerName(_:claimed:)`` with `router`'s gate; before it has one, the claimed name from inside the app and none
    /// for a socket request.
    public static func askerName(on router: ControlRouter?, _ connection: ControlConnectionID, claimed: String?) -> String? {
        guard let gate = router?.consentGate else { return connection == .inProcess ? claimed : nil }
        return gate.askerName(connection, claimed: claimed)
    }
}
