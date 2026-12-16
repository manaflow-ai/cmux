import Foundation

/// What a control request can do that macOS or a browser would ask the person about first: run commands as them,
/// reach their signed-in browser pages, read their files, hand out their account's sign-in or their Keychain's
/// secrets, or turn on the microphone. A program the person did not start inside cmux asks the person before cmux
/// does any of it for the program, as macOS asks before one app automates another (Automation consent), and as Chrome
/// keeps automation away from the person's own profile.
public enum ControlSensitiveUse: String, CaseIterable, Sendable, Codable {
    /// Run commands in the person's cmux terminals, or have cmux run them later (a resume command, a harness).
    case terminalCommands
    /// Script the person's browser pages, or read what they show (signed-in pages, filled-in fields).
    case browserPages
    /// Read or change the browser's cookies and site storage.
    case browserCookies
    /// Read a file on this Mac (to send it to a page, or a video's frames).
    case localFiles
    /// The person's cmux account sign-in: its token, or a code that signs another device in.
    case accountSignIn
    /// Keys and join lines that let other machines use the person's cmux Cloud account.
    case cloudKeys
    /// Values from the person's Keychain, sent to a machine or an agent chat.
    case secrets
    /// Dictation: the microphone.
    case microphone
    /// A method no one has put in a tier yet (``ControlSensitiveTier/reviewed``): asked, so a new method is never
    /// open to every program by default.
    case unreviewed
}

/// Who a part of the tier asks.
public enum ControlSensitiveLevel: String, Sendable, Codable, Comparable {
    /// Programs started outside cmux ask; agents and commands in cmux terminals do not.
    case outsideCallers
    /// Every program asks, agents in cmux terminals too; only cmux's own code (by its signature) does not.
    case allCallersExceptOwnCode

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs == .outsideCallers && rhs == .allCallersExceptOwnCode }
}

/// One thing a request needs the person's yes for, and who has to ask.
public struct ControlSensitiveNeed: Sendable, Hashable {
    public var use: ControlSensitiveUse
    public var level: ControlSensitiveLevel

    public init(_ use: ControlSensitiveUse, _ level: ControlSensitiveLevel) {
        self.use = use
        self.level = level
    }
}
