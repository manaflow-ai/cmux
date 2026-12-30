public import Foundation
public import CmuxNextBrowserCore

/// Reads new messages from Mail.app over Apple Events, through `osascript` (JXA)
/// (plans/cmux-next/email-verification-autofill/DESIGN.md "Email sources"). The first read
/// shows macOS's "cmux wants to control Mail" prompt; nothing else needs a credential.
///
/// It never launches Mail: when Mail is not running it returns no messages. It asks Mail only
/// for inbox messages of the opted-in accounts received since the wait started, at most 20 per
/// account, and keeps nothing. Each
/// email's sender is the bare From address; its ``VerificationEmail/senderAuthenticated`` comes
/// from the topmost `Authentication-Results` header (the receiving server's), aligned with the
/// From domain. HTML link targets are not read (only links in the text body).
///
/// ```swift
/// let source = MailAppVerificationSource()                 // the app
/// let fake = MailAppVerificationSource(runner: FakeRunner()) // tests
/// ```
public nonisolated struct MailAppVerificationSource: VerificationEmailSource {
    /// Why a read failed.
    public enum Failure: Error, Sendable, Hashable {
        /// The person refused (or has not yet allowed) cmux to control Mail (error -1743).
        case notAuthorized
        /// `osascript` failed otherwise; its message.
        case scriptFailed(String)
        /// The output was not the JSON the script writes.
        case unreadableOutput
    }

    private let runner: any VerificationScriptRunning

    /// - Parameter runner: Runs `osascript` (``OsascriptRunner`` in the app, a fake in tests).
    public init(runner: any VerificationScriptRunning = OsascriptRunner()) {
        self.runner = runner
    }

    /// The JXA program: argument 1 is the earliest arrival time in milliseconds since 1970.
    package static let script = """
    function run(argv) {
      const since = new Date(Number(argv[0]));
      const wanted = JSON.parse(argv[1] || '[]').map((a) => a.toLowerCase());
      const mail = Application('Mail');
      if (!mail.running()) return '[]';
      const out = [];
      for (const account of mail.accounts()) {
        let addresses = [];
        try { addresses = account.emailAddresses().map((a) => String(a).toLowerCase()); } catch (e) { continue; }
        const address = addresses.find((a) => wanted.includes(a));
        if (!address) continue;
        let inbox;
        try { inbox = account.mailboxes.byName('INBOX'); inbox.name(); } catch (e) { try { inbox = account.mailboxes.byName('Inbox'); inbox.name(); } catch (e2) { continue; } }
        const found = inbox.messages.whose({ dateReceived: { _greaterThan: since } })();
        for (const m of found.slice(0, 20)) {
          try {
            out.push({ id: m.messageId(), sender: m.sender(), subject: m.subject(), account: address,
                       content: (m.content() || '').slice(0, 20000), received: m.dateReceived().getTime(),
                       headers: (m.allHeaders() || '').slice(0, 20000) });
          } catch (e) {}
        }
      }
      return JSON.stringify(out);
    }
    """

    /// Lists the addresses of Mail's accounts; reads no message.
    package static let accountsScript = """
    function run() {
      const mail = Application('Mail');
      if (!mail.running()) return '[]';
      const out = [];
      for (const account of mail.accounts()) {
        try { for (const a of account.emailAddresses()) out.push(String(a).toLowerCase()); } catch (e) {}
      }
      return JSON.stringify(out);
    }
    """

    @concurrent public func emails(receivedSince since: Date, accounts: Set<String>) async throws -> [VerificationEmail] {
        guard !accounts.isEmpty else { return [] }
        let milliseconds = String(Int64((since.timeIntervalSince1970 * 1000).rounded(.down)))
        let wanted = String(decoding: (try? JSONSerialization.data(withJSONObject: accounts.sorted())) ?? Data("[]".utf8), as: UTF8.self)
        let output = try await run(["-l", "JavaScript", "-e", Self.script, milliseconds, wanted])
        guard let rows = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]] else {
            throw Failure.unreadableOutput
        }
        // The script already skips other accounts; this keeps that true whatever Mail answers.
        return rows.compactMap(Self.email).filter { $0.account.map(accounts.contains) == true }
    }

    @concurrent public func availableAccounts() async throws -> [String] {
        let output = try await run(["-l", "JavaScript", "-e", Self.accountsScript])
        guard let addresses = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String] else { throw Failure.unreadableOutput }
        var unique: [String] = []
        for address in addresses where !unique.contains(address) { unique.append(address) }
        return unique
    }

    private func run(_ arguments: [String]) async throws -> String {
        do {
            return try await runner.run(arguments)
        } catch let failure as VerificationScriptFailure {
            throw failure.message.contains("-1743") || failure.message.localizedCaseInsensitiveContains("not authorized")
                ? Failure.notAuthorized : Failure.scriptFailed(failure.message)
        }
    }

    private static func email(_ row: [String: Any]) -> VerificationEmail? {
        guard let id = row["id"] as? String, let sender = row["sender"] as? String,
              let received = (row["received"] as? NSNumber)?.doubleValue,
              let address = Self.address(sender) else { return nil }
        let headers = row["headers"] as? String ?? ""
        return VerificationEmail(
            id: "mail:\(id)", senderAddress: address,
            senderAuthenticated: Self.authenticated(headers: headers, fromDomain: address.split(separator: "@").last.map { $0.lowercased() } ?? ""),
            subject: row["subject"] as? String ?? "", body: row["content"] as? String ?? "", links: [],
            receivedAt: Date(timeIntervalSince1970: received / 1000), account: row["account"] as? String
        )
    }

    /// The bare address of `Name <user@host>` or `user@host`.
    package static func address(_ sender: String) -> String? {
        var text = sender.trimmingCharacters(in: .whitespaces)
        if let open = text.lastIndex(of: "<"), let close = text.lastIndex(of: ">"), open < close {
            text = String(text[text.index(after: open)..<close])
        }
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        return text
    }

    /// The topmost `Authentication-Results` header's verdict for `fromDomain`: false when DMARC
    /// or an aligned DKIM signature failed, true when DMARC or an aligned DKIM signature passed,
    /// nil otherwise. Only the topmost header counts: the receiving server adds it, a sender
    /// can add others below it.
    package static func authenticated(headers: String, fromDomain: String) -> Bool? {
        guard !fromDomain.isEmpty else { return nil }
        let unfolded: String?
        if let fast = topAuthenticationResultsFast(headers) {
            unfolded = fast
        } else {
            unfolded = topAuthenticationResultsSlowPath(headers)
        }
        guard let rawResults = unfolded else { return nil }
        let results = rawResults.lowercased()

        func aligned(_ clause: Substring, key: String) -> Bool {
            guard let range = clause.range(of: key) else { return false }
            let domain = clause[range.upperBound...].prefix { !$0.isWhitespace && $0 != ";" }
            if domain == fromDomain { return true }
            if fromDomain.count > domain.count + 1,
               fromDomain.hasSuffix(domain),
               fromDomain[fromDomain.index(fromDomain.endIndex, offsetBy: -(domain.count + 1))] == "." {
                return true
            }
            if domain.count > fromDomain.count + 1,
               domain.hasSuffix(fromDomain),
               domain[domain.index(domain.endIndex, offsetBy: -(fromDomain.count + 1))] == "." {
                return true
            }
            return false
        }

        var dkimFailAligned = false
        var dmarcPassAligned = false
        var dkimPassAligned = false
        for rawClause in results.split(separator: ";") {
            let clause = trimWhitespace(rawClause)
            if clause.hasPrefix("dmarc=fail") { return false }
            if !dkimFailAligned && clause.hasPrefix("dkim=fail") && aligned(clause, key: "header.d=") {
                dkimFailAligned = true
            }
            if !dmarcPassAligned && clause.hasPrefix("dmarc=pass") && aligned(clause, key: "header.from=") {
                dmarcPassAligned = true
            }
            if !dkimPassAligned && clause.hasPrefix("dkim=pass") && aligned(clause, key: "header.d=") {
                dkimPassAligned = true
            }
        }
        if dkimFailAligned { return false }
        if dmarcPassAligned || dkimPassAligned { return true }
        return nil
    }

    /// Reference implementation kept for parity tests and benchmarking.
    package static func authenticatedSlowPath(headers: String, fromDomain: String) -> Bool? {
        guard let results = topAuthenticationResultsSlowPath(headers)?.lowercased(), !fromDomain.isEmpty else { return nil }
        let clauses = results.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func aligned(_ clause: String, key: String) -> Bool {
            guard let range = clause.range(of: "\(key)=") else { return false }
            let domain = clause[range.upperBound...].prefix { !$0.isWhitespace && $0 != ";" }
            let d = String(domain)
            return d == fromDomain || fromDomain.hasSuffix("." + d) || d.hasSuffix("." + fromDomain)
        }
        if clauses.contains(where: { $0.hasPrefix("dmarc=fail") }) { return false }
        if clauses.contains(where: { $0.hasPrefix("dkim=fail") && aligned($0, key: "header.d") }) { return false }
        if clauses.contains(where: { $0.hasPrefix("dmarc=pass") && aligned($0, key: "header.from") }) { return true }
        if clauses.contains(where: { $0.hasPrefix("dkim=pass") && aligned($0, key: "header.d") }) { return true }
        return nil
    }

    private static let authResultsPrefix: [UInt8] = Array("authentication-results:".utf8)

    /// Single-pass UTF-8 scanner that extracts the first `Authentication-Results:` header and its
    /// folded continuation lines, stopping immediately once the header ends without splitting or
    /// lowercasing the rest of the header block. Returns `.some(value)` on fast-path completion or
    /// `nil` to signal fallback on Unicode newlines/whitespace.
    private static func topAuthenticationResultsFast(_ headers: String) -> String?? {
        let utf8 = headers.utf8
        let endIdx = utf8.endIndex
        var cursor = utf8.startIndex
        var value: String?

        while cursor <= endIdx {
            let lineStart = cursor
            var lineEnd = cursor
            while lineEnd < endIdx {
                let b = utf8[lineEnd]
                if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C { break }
                if b == 0xC2 {
                    let next = utf8.index(after: lineEnd)
                    if next < endIdx && utf8[next] == 0x85 { return nil }
                } else if b == 0xE2 {
                    let n1 = utf8.index(after: lineEnd)
                    if n1 < endIdx && utf8[n1] == 0x80 {
                        let n2 = utf8.index(after: n1)
                        if n2 < endIdx && (utf8[n2] == 0xA8 || utf8[n2] == 0xA9) { return nil }
                    }
                }
                utf8.formIndex(after: &lineEnd)
            }

            if let current = value {
                guard lineStart < lineEnd else { break }
                let first = utf8[lineStart]
                guard first == 0x20 || first == 0x09 else { break }
                guard let trimmed = trimASCIIHorizontalSpace(headers, start: lineStart, end: lineEnd) else { return nil }
                value = current + " " + trimmed
            } else if hasAuthResultsPrefix(utf8, lineStart: lineStart, lineEnd: lineEnd) {
                let valueStart = utf8.index(lineStart, offsetBy: authResultsPrefix.count)
                guard let trimmed = trimASCIIHorizontalSpace(headers, start: valueStart, end: lineEnd) else { return nil }
                value = String(trimmed)
            }

            guard lineEnd < endIdx else { break }
            cursor = utf8.index(after: lineEnd)
        }
        return .some(value)
    }

    private static func hasAuthResultsPrefix(
        _ utf8: String.UTF8View,
        lineStart: String.UTF8View.Index,
        lineEnd: String.UTF8View.Index
    ) -> Bool {
        var idx = lineStart
        for expected in authResultsPrefix {
            guard idx < lineEnd else { return false }
            let b = utf8[idx]
            let lower = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
            if lower != expected { return false }
            utf8.formIndex(after: &idx)
        }
        return true
    }

    private static func trimASCIIHorizontalSpace(
        _ text: String,
        start: String.UTF8View.Index,
        end: String.UTF8View.Index
    ) -> Substring? {
        let utf8 = text.utf8
        var s = start
        var e = end
        while s < e {
            let b = utf8[s]
            if b == 0x20 || b == 0x09 {
                utf8.formIndex(after: &s)
            } else if b >= 0x80 {
                if let scalar = text[s..<e].unicodeScalars.first, CharacterSet.whitespaces.contains(scalar) { return nil }
                break
            } else {
                break
            }
        }
        while e > s {
            let prev = utf8.index(before: e)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                e = prev
            } else if b >= 0x80 {
                if let scalar = text[s..<e].unicodeScalars.last, CharacterSet.whitespaces.contains(scalar) { return nil }
                break
            } else {
                break
            }
        }
        return text[s..<e]
    }

    private static func trimWhitespace(_ s: Substring) -> Substring {
        var start = s.startIndex
        var end = s.endIndex
        while start < end && s[start].isWhitespace { s.formIndex(after: &start) }
        while end > start {
            let prev = s.index(before: end)
            if !s[prev].isWhitespace { break }
            end = prev
        }
        return s[start..<end]
    }

    /// The first `Authentication-Results` header with its continuation lines unfolded.
    private static func topAuthenticationResultsSlowPath(_ headers: String) -> String? {
        var value: String?
        for line in headers.components(separatedBy: .newlines) {
            if let current = value {
                guard line.first == " " || line.first == "\t" else { break }
                value = current + " " + line.trimmingCharacters(in: .whitespaces)
            } else if line.lowercased().hasPrefix("authentication-results:") {
                value = String(line.dropFirst("authentication-results:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return value
    }
}
