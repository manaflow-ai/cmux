// What the agent pane sent to and received from acpmux, for the ACP
// inspector and log export: every JSON-RPC request, reply and notification
// on the pane's WebSocket, with timing, plus the socket's lifecycle
// (connects, closes, errors, reconnects). One log per page, kept across
// reconnects and fresh handshakes, so a drop and what led to it stay visible.
//
// Bounded: at most MAX_ENTRIES entries and MAX_TEXT_CHARS of message text
// (about 4 MB as UTF-16). Each message keeps at most MAX_PAYLOAD_CHARS of its
// text. The oldest entries go first. Nothing is written to disk unless
// someone exports the log.

export const MAX_ENTRIES = 2_000;
export const MAX_TEXT_CHARS = 2 * 1024 * 1024;
export const MAX_PAYLOAD_CHARS = 16 * 1024;
/// Hidden-tab wire log budget when no inspector is listening (~256 KB UTF-16 instead of 4 MB).
export const HIDDEN_WIRE_MAX_ENTRIES = 128;
export const HIDDEN_WIRE_MAX_TEXT_CHARS = 128 * 1024;

export type WireKind = "request" | "notification" | "response" | "error" | "invalid" | "lifecycle";

export type WireEntry = {
  /** Order within this page. */
  seq: number;
  /** Wall-clock milliseconds. */
  at: number;
  /** `out` to acpmux, `in` from it, `local` for socket lifecycle. */
  dir: "out" | "in" | "local";
  kind: WireKind;
  method?: string;
  id?: number;
  /** Replies and errors: time since the request went out. */
  latencyMs?: number;
  /** Length of the message text, in UTF-16 code units. */
  size?: number;
  /** The message text, cut to MAX_PAYLOAD_CHARS. */
  text?: string;
  truncated?: boolean;
  /** Lifecycle events: what happened, for example `close` or `reconnect scheduled`. */
  event?: string;
  detail?: Record<string, unknown>;
};

export type WireStats = {
  entries: number;
  dropped: number;
  /// Characters of message text the log holds (at most MAX_TEXT_CHARS).
  textChars: number;
  /// The `seq` of the oldest entry kept: everything before it was dropped.
  oldestSeq?: number;
  requests: number;
  errors: number;
  inFlight: number;
  connects: number;
  closes: number;
  reconnects: number;
  /// Lost connections by cause: how often this page's chat reconnected, and why.
  lostBy: Record<string, number>;
  /// Full transcript replaces of the chat on screen (direct.ts `noteReplace`).
  transcriptReplaces: number;
  lastError?: string;
  latencyP50Ms?: number;
  latencyMaxMs?: number;
};

type Pending = { method: string; startedAt: number };

type Listener = () => void;

function percentile(sorted: number[], p: number): number | undefined {
  if (sorted.length === 0) return undefined;
  return sorted[Math.min(sorted.length - 1, Math.round((sorted.length - 1) * p))];
}

/** Removes the `token` query item from a URL, so a log never holds the daemon token. */
export function redactEndpoint(endpoint: string): string {
  try {
    const url = new URL(endpoint);
    url.searchParams.delete("token");
    return url.toString();
  } catch {
    return "(invalid endpoint)"; // l10n-allow: wire log text, never rendered
  }
}

const SECRET_SUBMIT = "_acpmux/secret_submit";
/// A Cloud sign-in's steps: the code, the key and the device code never reach the log.
const AGENT_LOGIN_SECRETS: Record<string, readonly string[]> = {
  "_acpmux/device_enroll": ["accessToken"],
  "_acpmux/device_hello": ["credential", "signature"],
  "_acpmux/device_challenge": ["credential"],
  "_acpmux/agent_login/finish": ["code"],
  "_acpmux/agent_login/api_key": ["key"],
  // Claude's pasted code on an account sign-in (the picker's Add account, cmux#68911).
  "_acpmux/account/sign_in.finish": ["code"],
};
const AGENT_LOGIN_START = "_acpmux/agent_login/start";
/// An account sign-in's start answers its device code too (`userCode`).
const ACCOUNT_SIGN_IN_START = "_acpmux/account/sign_in";

const DEVICE_ENROLL_SECRET_FIELDS = ["credential"] as const;
const LOGIN_USER_CODE_FIELDS = ["userCode"] as const;

function compareNumbers(left: number, right: number): number {
  return left - right;
}

/// A copy of `text` that holds its own characters. An engine's slice of a long string can point into the
/// string it came from (a V8 sliced string), so a log entry of a message's first MAX_PAYLOAD_CHARS kept the whole
/// message alive: a god chat's MB pages stayed in memory, uncounted by MAX_TEXT_CHARS. A JSON round trip builds a
/// new flat string (a cut surrogate pair survives it as the same lone code unit). Only a cut message pays the copy,
/// at most MAX_PAYLOAD_CHARS (test/acp-wire-log-retention.test.ts, and bench/stateGrowth.ts's chat-reopen scenario).
export function ownCopy(text: string): string {
  return JSON.parse(JSON.stringify(text)) as string;
}

/// `text` with `fields` of its `params` (or `result`) replaced, for the log.
function withoutFields(text: string, part: "params" | "result", fields: readonly string[]): string {
  try {
    const message = JSON.parse(text);
    const body = message?.[part];
    if (body && typeof body === "object") for (const field of fields) if (field in body) body[field] = "(secret)";
    return JSON.stringify(message);
  } catch {
    return "(secret answer)"; // l10n-allow: wire log text, never rendered
  }
}

/// A secret card's answer with its `value` replaced (cx-ncc.42): the log can be exported.
function withoutSecret(text: string): string {
  try {
    const message = JSON.parse(text);
    if (message?.params && typeof message.params === "object" && "value" in message.params)
      message.params.value = "(secret)";
    return JSON.stringify(message);
  } catch {
    return "(secret answer)"; // l10n-allow: wire log text, never rendered
  }
}

export class AcpWireLog {
  private logRing: (WireEntry | undefined)[] = [];
  private logHead = 0;
  private logSize = 0;
  private bytes = 0; // characters of text held
  private nextSeq = 1;
  private droppedCount = 0;
  private pending = new Map<number, Pending>();
  private latRing: number[] = [];
  private latHead = 0;
  private latSize = 0;
  private counters = { requests: 0, errors: 0, connects: 0, closes: 0, reconnects: 0, transcriptReplaces: 0 };
  /// Established connections lost, by cause (`lost`'s `cause`: a close's code, `stalled …`, `liveness`).
  private lostBy: Record<string, number> = {};
  private lastError?: string;
  private listeners = new Set<Listener>();
  private listenersSnapshot: Listener[] | null = null;
  private readonly now: () => number;
  private readonly clock: () => number;

  /** `now` is wall-clock time for entries; `clock` is a monotonic clock for latency. */
  constructor(now: () => number = Date.now, clock: () => number = () => performance.now()) {
    this.now = now;
    this.clock = clock;
  }

  /** A request or notification the pane sent. A secret card's answer is logged without its value. */
  sent(text: string, method: string, id?: number): void {
    if (id !== undefined) {
      this.counters.requests += 1;
      this.pending.set(id, { method, startedAt: this.clock() });
    }
    const logged =
      method === SECRET_SUBMIT
        ? withoutSecret(text)
        : AGENT_LOGIN_SECRETS[method]
          ? withoutFields(text, "params", AGENT_LOGIN_SECRETS[method]!)
          : text;
    this.pushEntry(
      this.makeEntry(
        "out",
        id === undefined ? "notification" : "request",
        logged,
        method,
        id,
        undefined,
        undefined,
        undefined,
      ),
    );
  }

  /**
   * A message acpmux sent. `parsed`: the frame as its receiver already parsed it (null when it is
   * not a JSON object), so a frame is parsed once (HOT PATH AUDIT area F, row W2).
   */
  received(text: string, parsed?: Record<string, unknown> | null): void {
    let message: any;
    if (parsed !== undefined) message = parsed;
    else
      try {
        message = JSON.parse(text);
      } catch {
        message = null;
      }
    if (message === null || typeof message !== "object") {
      this.pushEntry(this.makeEntry("in", "invalid", text, undefined, undefined, undefined, undefined, undefined));
      return;
    }
    if (typeof message?.id === "number" && !("method" in message)) {
      const request = this.pending.get(message.id);
      this.pending.delete(message.id);
      const latencyMs = request ? Math.round((this.clock() - request.startedAt) * 100) / 100 : undefined;
      if (latencyMs !== undefined) this.recordLatency(latencyMs);
      const failed = message.error !== undefined;
      if (failed) {
        this.counters.errors += 1;
        this.lastError = `${request?.method ?? `request ${message.id}`}: ${String(message.error?.message ?? "error")}`;
      }
      const loggedText =
        request?.method === "_acpmux/device_enroll"
          ? withoutFields(text, "result", DEVICE_ENROLL_SECRET_FIELDS)
          : request?.method === AGENT_LOGIN_START || request?.method === ACCOUNT_SIGN_IN_START
            ? withoutFields(text, "result", LOGIN_USER_CODE_FIELDS)
            : text;
      this.pushEntry(
        this.makeEntry(
          "in",
          failed ? "error" : "response",
          loggedText,
          request?.method,
          message.id,
          latencyMs,
          undefined,
          undefined,
        ),
      );
      return;
    }
    this.pushEntry(
      this.makeEntry(
        "in",
        "notification",
        text,
        typeof message?.method === "string" ? message.method : undefined,
        undefined,
        undefined,
        undefined,
        undefined,
      ),
    );
  }

  /** A change of the socket: connecting, open, connected, close, error, reconnect scheduled, lost. */
  lifecycle(event: string, detail?: Record<string, unknown>): void {
    if (event === "connected") this.counters.connects += 1;
    if (event === "close") this.counters.closes += 1;
    // The app's panes never schedule a reconnect of their own: a lost connection asks the host for a
    // fresh client (`lost`), so that is what counts, by cause.
    if (event === "reconnect scheduled" || event === "lost") this.counters.reconnects += 1;
    if (event === "lost") {
      const cause = typeof detail?.cause === "string" ? detail.cause : "unknown";
      this.lostBy[cause] = (this.lostBy[cause] ?? 0) + 1;
    }
    if (event === "transcript replaced") this.counters.transcriptReplaces += 1;
    if (event === "error" || event === "connect failed")
      this.lastError = `${event}${detail?.message ? `: ${String(detail.message)}` : ""}`;
    if (event === "close") {
      // Requests still out when the socket closes never get a reply.
      for (const [id, request] of this.pending)
        this.pushEntry(
          this.makeEntry("local", "lifecycle", undefined, request.method, id, undefined, "abandoned", undefined),
        );
      this.pending.clear();
    }
    this.pushEntry(this.makeEntry("local", "lifecycle", undefined, undefined, undefined, undefined, event, detail));
  }

  entries(): WireEntry[] {
    const size = this.logSize;
    if (size === 0) return [];
    const ring = this.logRing;
    const cap = ring.length;
    const head = this.logHead;
    if (head === 0 && size === cap) return ring.slice() as WireEntry[];
    const out: WireEntry[] = [];
    for (let i = 0; i < size; i += 1) {
      out.push(ring[(head + i) % cap]!);
    }
    return out;
  }

  stats(): WireStats {
    const latSize = this.latSize;
    let sorted: number[];
    if (latSize === 0) {
      sorted = [];
    } else {
      const ring = this.latRing;
      const cap = ring.length;
      const head = this.latHead;
      sorted = [];
      for (let i = 0; i < latSize; i += 1) sorted.push(ring[(head + i) % cap]!);
      sorted.sort(compareNumbers);
    }
    return {
      entries: this.logSize,
      dropped: this.droppedCount,
      textChars: this.bytes,
      oldestSeq: this.logSize > 0 ? this.logRing[this.logHead]!.seq : undefined,
      ...this.counters,
      lostBy: { ...this.lostBy },
      inFlight: this.pending.size,
      lastError: this.lastError,
      latencyP50Ms: percentile(sorted, 0.5),
      latencyMaxMs: sorted.length ? sorted[sorted.length - 1] : undefined,
    };
  }

  /** The log as JSON Lines: a header line, then one line per entry, oldest first. */
  exportJsonl(header: Record<string, unknown> = {}): string {
    const lines = [
      JSON.stringify({
        type: "acp-wire-log",
        exportedAt: new Date(this.now()).toISOString(),
        ...header,
        stats: this.stats(),
      }),
    ];
    const size = this.logSize;
    const ring = this.logRing;
    const cap = ring.length;
    const head = this.logHead;
    for (let i = 0; i < size; i += 1) {
      lines.push(JSON.stringify(ring[(head + i) % cap]!));
    }
    return `${lines.join("\n")}\n`;
  }

  /** Trims old wire entries when a tab stays hidden and no inspector is observing, preserving counters. */
  trimForHidden(maxEntries = HIDDEN_WIRE_MAX_ENTRIES, maxTextChars = HIDDEN_WIRE_MAX_TEXT_CHARS): number {
    if (this.listeners.size > 0) return 0;
    let trimmed = 0;
    while (this.logSize > maxEntries || (this.bytes > maxTextChars && this.logSize > 1)) {
      this.dropOldest();
      trimmed += 1;
    }
    return trimmed;
  }

  clear(): void {
    this.logRing = [];
    this.logHead = 0;
    this.logSize = 0;
    this.bytes = 0;
    this.droppedCount = 0;
    this.latRing = [];
    this.latHead = 0;
    this.latSize = 0;
    this.notify();
  }

  subscribe(listener: Listener): () => void {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  }

  private makeEntry(
    dir: WireEntry["dir"],
    kind: WireKind,
    rawText: string | undefined,
    method: string | undefined,
    id: number | undefined,
    latencyMs: number | undefined,
    event: string | undefined,
    detail: Record<string, unknown> | undefined,
  ): WireEntry {
    const entry: WireEntry = { seq: this.nextSeq++, at: this.now(), dir, kind };
    if (method !== undefined) entry.method = method;
    if (id !== undefined) entry.id = id;
    if (latencyMs !== undefined) entry.latencyMs = latencyMs;
    if (rawText !== undefined) {
      const truncated = rawText.length > MAX_PAYLOAD_CHARS;
      entry.size = rawText.length;
      entry.text = truncated ? ownCopy(rawText.slice(0, MAX_PAYLOAD_CHARS)) : rawText;
      if (truncated) entry.truncated = true;
    }
    if (event !== undefined) entry.event = event;
    if (detail !== undefined) entry.detail = detail;
    return entry;
  }

  private recordLatency(latencyMs: number): void {
    if (this.latRing.length < MAX_ENTRIES) {
      this.latRing.push(latencyMs);
      this.latSize += 1;
      return;
    }
    if (this.latSize < MAX_ENTRIES) {
      this.latRing[(this.latHead + this.latSize) % MAX_ENTRIES] = latencyMs;
      this.latSize += 1;
      return;
    }
    this.latRing[this.latHead] = latencyMs;
    this.latHead = (this.latHead + 1) % MAX_ENTRIES;
  }

  private dropOldest(): void {
    const cap = this.logRing.length;
    const dropped = this.logRing[this.logHead]!;
    this.logRing[this.logHead] = undefined;
    this.logHead = this.logHead + 1 === cap ? 0 : this.logHead + 1;
    this.logSize -= 1;
    this.bytes -= dropped.text?.length ?? 0;
    this.droppedCount += 1;
  }

  private pushEntry(full: WireEntry): void {
    this.bytes += full.text?.length ?? 0;
    if (this.logSize < this.logRing.length) {
      this.logRing[(this.logHead + this.logSize) % this.logRing.length] = full;
      this.logSize += 1;
    } else if (this.logRing.length < MAX_ENTRIES) {
      if (this.logHead === 0) {
        this.logRing.push(full);
      } else {
        // Grow contiguous buffer up to MAX_ENTRIES by linearizing once only when full.
        const next: (WireEntry | undefined)[] = [];
        const cap = this.logRing.length;
        for (let i = 0; i < this.logSize; i += 1) next.push(this.logRing[(this.logHead + i) % cap]!);
        next.push(full);
        this.logRing = next;
        this.logHead = 0;
      }
      this.logSize += 1;
    } else {
      this.dropOldest();
      this.logRing[(this.logHead + this.logSize) % MAX_ENTRIES] = full;
      this.logSize += 1;
    }
    while (this.bytes > MAX_TEXT_CHARS && this.logSize > 1) {
      this.dropOldest();
    }
    this.notify();
  }

  private notify(): void {
    if (this.listeners.size === 0) return;
    if (this.listenersSnapshot === null) {
      const snap: Listener[] = [];
      for (const listener of this.listeners) snap.push(listener);
      this.listenersSnapshot = snap;
    }
    const snap = this.listenersSnapshot;
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
  }
}

/** The page's log. One agent pane is one page. */
export const acpWire = new AcpWireLog();
