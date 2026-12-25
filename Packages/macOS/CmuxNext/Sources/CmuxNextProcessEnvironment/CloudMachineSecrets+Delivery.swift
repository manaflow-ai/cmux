import CryptoKit
public import Foundation

/// The terminal receiver: how `cmux cloud deliver-secrets` reaches an own SSH machine or an acpmux peer
/// (SSHMachineSecrets, CloudHandlers+OwnMachineSecrets), which have no carrier. Cloud machines never use it:
/// their values are sealed to the machine's daemon (`secrets-v1`, ``CloudMachineSecrets``).
///
/// A value travels only over the ssh session, typed into a short-lived terminal that runs ``receiver``
/// with echo off: never through an argv or a log. Only the receiver, which holds no secret, and its ticket
/// (``ticket(nonce:key:names:)``: a one-time nonce, a payload key and the names, no value) are installed
/// first; the receiver reads and removes the ticket before anything else. It prints ``ready`` and the nonce
/// once echo is off, reads base64 lines up to ``end``, writes the file and answers ``ok`` or ``error`` with a
/// fixed code.
extension CloudMachineSecrets {
    public static let receiverPath = "/home/cmux/.cmux/machine-config/receive-secrets"
    /// The receiver's ticket, in the work user's 0700 folder beside it.
    public static let ticketPath = "/home/cmux/.cmux/machine-config/receive-secrets.ticket"
    public static let ready = "CMUX-SECRETS-READY"
    public static let end = "CMUX-SECRETS-END"
    public static let ok = "CMUX-SECRETS-OK"
    public static let error = "CMUX-SECRETS-ERR"
    /// How long the receiver waits for the whole payload before it gives up (and the Mac waits for each answer).
    public static let waitSeconds = 60

    /// The bytes typed into the receiver: base64 of `NAME=value` lines, 76 columns a line, then
    /// ``mac`` with the SHA-256 of `key`, a line feed and those lines, then ``end`` and `key`. `key`
    /// reaches the receiver only in its ticket and is never printed, so text another client types
    /// into the terminal (it sees the screen, never the ticket) can only make the delivery fail:
    /// the receiver keeps the old set unless both match. A value is one line (`cmux cloud secret set`
    /// refuses line breaks).
    public static func payload(_ values: [(name: String, value: String)], key: String) -> Data {
        let body = values.map { "\($0.name)=\($0.value)\n" }.joined()
        var encoded = Data(body.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        if !encoded.isEmpty { encoded += "\n" }
        let digest = SHA256.hash(data: Data((key + "\n" + encoded).utf8)).map { String(format: "%02x", $0) }.joined()
        return Data((encoded + "\(mac) \(digest)\n\(end) \(key)\n").utf8)
    }

    public static let mac = "CMUX-SECRETS-MAC"

    /// The receiver's ticket: the nonce, the payload key and the names it may write (space-separated),
    /// a line each. No value.
    public static func ticket(nonce: String, key: String, names: [String]) -> Data {
        Data("\(nonce)\n\(key)\n\(names.joined(separator: " "))\n".utf8)
    }

    /// The calls a delivery makes (the ticket over the file API, the rest over the machine's daemon
    /// link), so a test records them.
    public struct Link: Sendable {
        /// Writes the receiver's ticket (``ticketPath``).
        public var writeTicket: @Sendable (_ ticket: Data) async throws -> Void
        /// Starts `argv` in a new terminal; answers its handle.
        public var start: @Sendable (_ argv: [String]) async throws -> String
        /// Waits until the terminal's screen matches `pattern` (a regex); answers the screen text.
        public var waitFor: @Sendable (_ terminal: String, _ pattern: String, _ seconds: Int) async throws -> String
        /// Types `bytes` into the terminal.
        public var type: @Sendable (_ terminal: String, _ bytes: Data) async throws -> Void
        public var close: @Sendable (_ terminal: String) async -> Void

        public init(writeTicket: @escaping @Sendable (Data) async throws -> Void,
                    start: @escaping @Sendable ([String]) async throws -> String,
                    waitFor: @escaping @Sendable (String, String, Int) async throws -> String,
                    type: @escaping @Sendable (String, Data) async throws -> Void,
                    close: @escaping @Sendable (String) async -> Void) {
            self.writeTicket = writeTicket
            self.start = start
            self.waitFor = waitFor
            self.type = type
            self.close = close
        }
    }

    public struct DeliveryFailed: Error, Equatable {
        public var reason: String

        public init(reason: String) { self.reason = reason }
    }

    /// The receiver's error codes; any other answer is reported as `unexpected`, so nothing a
    /// machine prints (possibly a value) reaches an error.
    static let errorCodes: Set<String> = ["no-tty", "mkdir", "mktemp", "eof", "bad-base64", "bad-name", "bad-line", "duplicate", "write", "interrupted", "nonce", "bad-mac"]

    /// Runs the receiver in a new terminal, types the payload once it says echo is off, and closes
    /// the terminal. Answers how many names the machine wrote. `receiverAt` and `ticketAt` are where the
    /// link put them (an own machine's are under its own home, `SSHMachineSecrets`).
    public static func deliver(_ values: [(name: String, value: String)], over link: Link,
                               nonce: String = randomHex(), key: String = randomHex(),
                               receiverAt: String = receiverPath, ticketAt: String = ticketPath) async throws -> Int {
        // A set of any size: nothing here or in the receiver refuses it for its size.
        let typed = payload(values, key: key)
        // The names travel with the key: the receiver writes these and nothing else.
        try await link.writeTicket(ticket(nonce: nonce, key: key, names: values.map(\.name)))
        let terminal = try await link.start(["sh", receiverAt, ticketAt])
        let outcome: Result<String, any Error>
        do {
            let opened = try await link.waitFor(terminal, "\(ready) \(nonce)|\(error) [a-z-]+", waitSeconds)
            // The go-ahead must be the receiver's last word: an error after it means it already gave up.
            guard answer(opened, ready: true) == "\(ready) \(nonce)" else { throw DeliveryFailed(reason: code(opened)) }
            try await link.type(terminal, typed)
            // The answer carries a token only the receiver can make (it needs the key): an OK another
            // client typed onto the screen earlier never matches.
            outcome = .success(try await link.waitFor(terminal, "\(ok) \(values.count) \(okToken(key: key, count: values.count))|\(error) [a-z-]+", waitSeconds))
        } catch {
            outcome = .failure(error)
        }
        // Closed on every path, once: the receiver has ended, or is ended with its terminal.
        await link.close(terminal)
        let done = try outcome.get()
        guard answer(done) == "\(ok) \(values.count) \(okToken(key: key, count: values.count))" else { throw DeliveryFailed(reason: code(done)) }
        return values.count
    }

    /// The receiver's proof of success: the first 128 bits (32 hex digits) of SHA-256 of the key,
    /// `\nok ` and the count it wrote, so its whole line fits a narrow (60-column) terminal unwrapped.
    static func okToken(key: String, count: Int) -> String {
        String(SHA256.hash(data: Data("\(key)\nok \(count)".utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    /// 32 random hex digits (128 bits).
    public static func randomHex() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    /// The receiver's error code on `screen`, or `unexpected`.
    static func code(_ screen: String) -> String {
        guard let line = answer(screen), line.hasPrefix(error + " ") else { return "unexpected" }
        let code = String(line.dropFirst(error.count + 1))
        return errorCodes.contains(code) ? code : "unexpected"
    }

    /// The receiver's last answer line on `screen`.
    static func answer(_ screen: String, ready includeReady: Bool = false) -> String? {
        screen.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix(ok) || $0.hasPrefix(error) || (includeReady && $0.hasPrefix(ready)) }
    }
}
