// Errors that cross the wire as `{"t":"err",...}` and errors the session raises locally.
// Session-level codes live under `cmux.protocol.*`; op-level codes come from the IR
// (`<ns>.<code>`, for example `cmux.git.not_a_repo`).

export const ProtocolErrorCode = {
  /** The transport closed before the call finished. Retrying on a new session may succeed. */
  closed: "cmux.protocol.closed",
  /** The caller aborted the call through its AbortSignal. */
  cancelled: "cmux.protocol.cancelled",
  unknownOp: "cmux.protocol.unknown_op",
  unknownStream: "cmux.protocol.unknown_stream",
  invalidParams: "cmux.protocol.invalid_params",
  invalidResult: "cmux.protocol.invalid_result",
  invalidEvent: "cmux.protocol.invalid_event",
  /** A local handler threw something that was not a ProtocolError. */
  internal: "cmux.protocol.internal",
  /** The peer sent stream bytes beyond the credit it was granted. */
  creditExceeded: "cmux.protocol.credit_exceeded",
  streamAborted: "cmux.protocol.stream_aborted",
  authRefused: "cmux.protocol.auth_refused",
  /** The token expired mid-session; reconnect with a refreshed token. Retryable. */
  tokenExpired: "cmux.protocol.token_expired",
  /** The token or its scopes do not allow the op. */
  forbidden: "cmux.protocol.forbidden",
  /** The provider is overloaded. Retryable. */
  busy: "cmux.protocol.busy",
  /** A malformed envelope or frame (bad id range, missing field, bad JSON). */
  badMessage: "cmux.protocol.bad_message",
  /** The router was asked to carry a data-plane op; talk to the provider directly. */
  notRouted: "cmux.protocol.not_routed",
  tooLarge: "cmux.protocol.too_large",
} as const;

export interface ValidationIssue {
  /** JSON Pointer-like path into the checked value, "" for the root. */
  path: string;
  message: string;
}

const EMPTY_ERROR_OPTIONS: { retryable?: boolean; details?: Record<string, unknown> } = {};

export class ProtocolError extends Error {
  readonly code: string;
  readonly retryable: boolean;
  readonly details: Record<string, unknown> | undefined;

  constructor(
    code: string,
    message: string,
    options: { retryable?: boolean; details?: Record<string, unknown> } = EMPTY_ERROR_OPTIONS,
  ) {
    super(message);
    this.name = "ProtocolError";
    this.code = code;
    this.retryable = options.retryable ?? false;
    this.details = options.details;
  }

  static fromIssues(code: string, what: string, issues: readonly ValidationIssue[]): ProtocolError {
    const limit = Math.min(5, issues.length);
    let summary = "";
    for (let i = 0; i < limit; i += 1) {
      const issue = issues[i]!;
      if (i > 0) summary += "; ";
      summary += `${issue.path || "/"}: ${issue.message}`;
    }
    return new ProtocolError(code, `${what}: ${summary}`, { details: { issues: issues.slice(0, 20) } });
  }
}
