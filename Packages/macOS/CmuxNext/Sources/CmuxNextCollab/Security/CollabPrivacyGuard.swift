public import Foundation

/// Snapshot of a cmux workspace supplied by the app bridge when displaying private vs shareable workspaces.
public nonisolated struct CollabWorkspaceCandidate: Sendable, Hashable, Identifiable {
    /// Whether the workspace runs locally on this Mac or on a remote host.
    public enum Locality: String, Sendable, Hashable {
        case local
        case remote
    }

    /// Workspace identifier in cmux.
    public var id: String
    /// Owning machine identifier (`"local"`, `"ssh-..."`, cloud machine id, or `"server-..."`).
    public var machineID: String
    /// Locality classification.
    public var locality: Locality
    /// Display title in cmux.
    public var title: String
    /// Human-readable remote host name when remote; nil for local workspaces.
    public var remoteHostLabel: String?

    /// Creates a workspace candidate for the UI and privacy guard.
    public init(
        id: String,
        machineID: String,
        locality: Locality,
        title: String,
        remoteHostLabel: String? = nil
    ) {
        self.id = id
        self.machineID = machineID
        self.locality = locality
        self.title = title
        self.remoteHostLabel = remoteHostLabel
    }

    /// True only for genuine remote workspaces; local workspaces are strictly private by construction.
    public var isEligibleForCollab: Bool {
        locality == .remote && machineID != "local" && !machineID.isEmpty && !id.hasPrefix("local_")
    }
}

/// Client-side enforcement of `contract.md` §1 and §3 privacy & security invariants:
/// - Local workspaces are strictly private and refused before any network request.
/// - Channel names are bounded to 1–80 non-control characters.
/// - Event bodies are bounded to 32 KiB encoded JSON and REJECT (never silently forward) terminal/input/output
///   fields, local filesystem paths, environment assignments, credentials, or secrets.
public nonisolated struct CollabPrivacyGuard: Sendable {
    /// Maximum encoded JSON payload size for an event body (`contract.md` §3: 32 KiB).
    public static let maxEventBodyBytes = 32 * 1024
    /// Maximum encoded JSON WebSocket frame size (`contract.md` §4: 64 KiB).
    public static let maxWebSocketFrameBytes = 64 * 1024

    /// Creates a privacy guard.
    public init() {}

    /// Filters a mixed list of cmux workspaces down to only remote workspaces eligible for explicit sharing.
    public func shareableRemoteWorkspaces(from candidates: [CollabWorkspaceCandidate]) -> [CollabWorkspaceCandidate] {
        candidates.filter(\.isEligibleForCollab)
    }

    /// Ensures `candidate` is a remote workspace; throws ``CollabError/localWorkspacePrivate`` if local.
    public func validateShareableWorkspace(_ candidate: CollabWorkspaceCandidate) throws {
        guard candidate.isEligibleForCollab else {
            throw CollabError.localWorkspacePrivate
        }
    }

    /// Ensures a raw workspace identifier does not belong to a known local workspace.
    public func validateRemoteWorkspaceID(_ workspaceID: String, localWorkspaceIDs: Set<String>) throws {
        let trimmed = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CollabError.rejectedPayload("Workspace identifier is required.")
        }
        if localWorkspaceIDs.contains(trimmed) || trimmed.hasPrefix("local_") || trimmed == "local" {
            throw CollabError.localWorkspacePrivate
        }
    }

    /// Validates an opaque metadata label such as `chief_context`, rejecting paths, tokens, or secrets (`contract.md` §9).
    public func validateOpaqueMetadataLabel(_ raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw CollabError.rejectedPayload("Metadata label must be 1 to 120 printable characters.")
        }
        try rejectForbiddenText(trimmed)
    }

    /// Validates a channel name (`contract.md` §3: 1–80 characters, no control characters).
    public func validateChannelName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard !stripped.isEmpty, stripped.count <= 80 else {
            throw CollabError.rejectedPayload("Channel name must be 1 to 80 characters.")
        }
        if stripped.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw CollabError.rejectedPayload("Channel name cannot contain control characters.")
        }
        return stripped
    }

    /// Validates an outbound event body before encoding, rejecting forbidden terms, local paths,
    /// credentials/secrets, or bodies exceeding 32 KiB (`contract.md` §3).
    public func validateEventBody(_ body: CollabChannelEvent.Body) throws {
        switch body {
        case let .message(text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw CollabError.rejectedPayload("Message cannot be empty.")
            }
            try rejectForbiddenText(text)
            let encoded = try JSONEncoder().encode(["text": text])
            guard encoded.count <= Self.maxEventBodyBytes else {
                throw CollabError.rejectedPayload("Message exceeds the 32 KiB limit.")
            }
        case let .collaboration(update):
            guard !update.resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !update.operation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CollabError.rejectedPayload("Collaboration update requires a resource and operation.")
            }
            try rejectForbiddenKeyOrValue(update.resourceID)
            try rejectForbiddenKeyOrValue(update.operation)
            let encoded = try JSONEncoder().encode(update)
            guard encoded.count <= Self.maxEventBodyBytes else {
                throw CollabError.rejectedPayload("Collaboration payload exceeds the 32 KiB limit.")
            }
        case .presence:
            break
        }
    }

    /// Validates an arbitrary JSON dictionary key set to ensure no terminal/path/env/secret fields exist.
    public func validateJSONKeys(_ keys: some Sequence<String>) throws {
        for key in keys {
            let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if Self.forbiddenKeys.contains(normalized) {
                throw CollabError.rejectedPayload("Rejected forbidden field '\(key)' in collaboration payload.")
            }
        }
    }

    private func rejectForbiddenKeyOrValue(_ value: String) throws {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if Self.forbiddenKeys.contains(lower) {
            throw CollabError.rejectedPayload("Collaboration metadata cannot reference terminal, path, or secret fields.")
        }
        try rejectForbiddenText(value)
    }

    private func rejectForbiddenText(_ text: String) throws {
        for pattern in Self.secretPatterns where matches(pattern: pattern, in: text) {
            throw CollabError.rejectedPayload("Refused to send text containing a credential or secret token.")
        }
        for pattern in Self.localPathPatterns where matches(pattern: pattern, in: text) {
            throw CollabError.rejectedPayload("Refused to send text containing a local filesystem path.")
        }
    }

    private func matches(pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static let forbiddenKeys: Set<String> = [
        "terminal", "terminal_id", "terminal_input", "terminal_output",
        "stdin", "stdout", "stderr", "pty", "input", "output", "command", "shell",
        "cwd", "path", "filepath", "file_path", "local_path",
        "env", "environment", "env_vars",
        "token", "access_token", "refresh_token", "secret", "password", "credential", "credentials", "api_key", "private_key", "authorization",
    ]

    private static let secretPatterns: [String] = [
        #"(?i)\bbearer\s+[A-Za-z0-9._\-+/=]{12,}"#,
        #"\bsk-[A-Za-z0-9_\-]{16,}\b"#,
        #"\bgh[pousr]_[A-Za-z0-9_]{16,}\b"#,
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"\bxox[baprs]-[A-Za-z0-9\-]{10,}\b"#,
        #"\beyJ[A-Za-z0-9._\-]{20,}\b"#,
        #"(?i)\b(?:api[_-]?key|access[_-]?token|secret|password)\s*[:=]\s*[^\s,;\"']{6,}"#,
    ]

    private static let localPathPatterns: [String] = [
        #"file://[^\s\"']+"#,
        #"(?<![A-Za-z0-9_])/(?:Users|home|private/var|var/folders)/[^\s\"')\]}>]+"#,
        #"(?<![A-Za-z0-9_])~/[^\s\"')\]}>]+"#,
    ]
}
