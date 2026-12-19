public import Foundation

/// Real-time WebSocket connection lifecycle for a `/v1/collab` channel room.
public nonisolated enum CollabConnectionState: Sendable, Equatable {
    /// Feature is disabled (`labs.teamsCollab == false`); zero network requests or sockets exist.
    case disabled
    /// Feature is enabled, awaiting sign-in or channel selection.
    case idle
    /// WebSocket upgrade in progress.
    case connecting
    /// Room WebSocket connected and synchronized at `memberEpoch`.
    case connected(memberEpoch: Int)
    /// Connection dropped; waiting for backoff before reconnecting with `after=<last_seq>`.
    case reconnecting(attempt: Int, reason: String)
    /// Live revocation (`t: "revoked"` / close code `1008`) or authorization loss; no auto-reconnect.
    case revoked(reason: String, memberEpoch: Int?)
}

/// Stable error codes returned by `/v1/collab` (`contract.md` §2) or enforced locally by the privacy guard.
public nonisolated enum CollabErrorCode: String, Sendable, Equatable, Codable {
    case invalidRequest = "collab.invalid_request"
    case invalidCursor = "collab.invalid_cursor"
    case invalidEvent = "collab.invalid_event"
    case unauthenticated = "auth.unauthenticated"
    case forbidden = "collab.forbidden"
    case notMember = "collab.not_member"
    case localPrivate = "collab.local_private"
    case notFound = "collab.not_found"
    case idempotencyConflict = "collab.idempotency_conflict"
    case alreadyShared = "collab.already_shared"
    case revoked = "collab.revoked"
    case archived = "collab.archived"
    case payloadTooLarge = "collab.payload_too_large"
    case rateLimited = "collab.rate_limited"
    case unavailable = "collab.unavailable"
}

/// Typed errors emitted by the collaboration transport, protocol decoder, and client privacy guard.
public nonisolated enum CollabError: Error, Sendable, Equatable {
    /// Feature is turned off (`labs.teamsCollab == false`); zero traffic is allowed.
    case featureDisabled
    /// Server rejected the request with an HTTP status, stable code, and message.
    case server(status: Int, code: CollabErrorCode?, rawCode: String?, message: String)
    /// Attempted to share or operate on a local workspace; local workspaces are strictly private.
    case localWorkspacePrivate
    /// Event body or channel name failed client-side validation (forbidden fields, paths, secrets, or size > 32 KiB).
    case rejectedPayload(String)
    /// Client lacks a valid bearer session token.
    case unauthenticated
    /// Endpoint is not configured or cannot be built.
    case unconfigured(String)
    /// Underlying network or JSON decoding failure.
    case transport(String)

    /// True when the error represents an authorization denial or privacy-masked `404` / `403` / `401`.
    public var isAccessDenied: Bool {
        switch self {
        case .unauthenticated:
            return true
        case let .server(status, code, _, _):
            if status == 401 || status == 403 || status == 404 || status == 410 { return true }
            return code == .forbidden || code == .notMember || code == .notFound || code == .revoked || code == .unauthenticated
        default:
            return false
        }
    }

    /// True when access was explicitly revoked (`410 collab.revoked` or `403`/`404` after revocation).
    public var isRevoked: Bool {
        if case let .server(status, code, _, _) = self {
            return status == 410 || code == .revoked
        }
        return false
    }

    /// True when the server reported `409 collab.idempotency_conflict`.
    public var isIdempotencyConflict: Bool {
        if case let .server(status, code, _, _) = self {
            return status == 409 && code == .idempotencyConflict
        }
        return false
    }

    /// Concise user-facing diagnostic message.
    public var diagnosticMessage: String {
        switch self {
        case .featureDisabled: return "Teams collaboration is disabled."
        case let .server(_, _, _, message): return message
        case .localWorkspacePrivate: return "Local workspaces stay private on this Mac and cannot be shared."
        case let .rejectedPayload(reason): return reason
        case .unauthenticated: return "Sign in to your cmux account to use Teams collaboration."
        case let .unconfigured(reason): return reason
        case let .transport(reason): return reason
        }
    }
}
