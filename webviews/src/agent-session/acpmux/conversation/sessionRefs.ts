// Agent session references in a reply: an agent link (`https://cmux.com/deeplink/agent?...`, the
// footer every PR carries, or the native `cmux://agent/<harness>/<session>`) and a `HOST/NAME`
// session name (`gcp-agent-lane-1/opus-session-info`), as an agent writes them in inline code.
// Leo, 2026-11-03: "these links aren't clickable... links like this be able to either open or go
// to these sessions inside a workspace if it's yours. only if it's yours/shared with you".
//
// A reference is found once per code span when its block renders (Markdown.tsx renderInline,
// memoized with the block), and resolved through acpmux (`_acpmux/resolve`, hub/locate.rs) at most
// once per reference, lazily: on hover, focus or click for a link, on idle for a name. The daemon
// resolves only sessions it lists, its own and its peers', which are the reader's own or shared
// with them; a reference it cannot resolve is someone else's (a link opens its web page) or no
// session at all (a name stays plain code).

import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { appHref, safeHref } from "../replyHref";

export type SessionRefTarget = {
  /// The session's id as the session list names it (what `chat.offer.open` with `sender` takes).
  sessionId: string;
  name?: string;
  host?: string;
  /// The harness it runs (`claude`, `codex`), when acpmux's answer names it.
  harness?: string;
};

export type AgentRef =
  /// An agent link: `href` is what a click opens when the session is not the reader's; `query` what
  /// `_acpmux/resolve` is asked (undefined: a link acpmux cannot resolve).
  | { kind: "link"; href: string; query?: string }
  /// A `HOST/NAME` that may name a session; it is one only if acpmux resolves it.
  | { kind: "name"; query: string };

/// What ends a URL (agent_link.rs `END`): a code span holds exactly the URL.
const WEB_LINK =
  /^https:\/\/(?:www\.)?cmux\.com(?:\/[a-z]{2}(?:-[A-Z]{2})?)?\/deeplink\/agent\/?(?:\?([^\s)>\]"'`]*))?$/;
/// The native agent link, which acpmux reads whole.
const NATIVE_LINK = /^cmux(?:-[a-z0-9-]+)?:\/\/agent\/[^\s)>\]"'`]+$/;
/// `HOST/NAME`: a machine name and a session name or id (session_name.rs's charset, `:` for an id).
const NAME_REF = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\/[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$/;
/// A file name's extension (`src/app.ts`), which no session name written as a reference carries.
const FILE_EXT = /\.[A-Za-z][A-Za-z0-9]{0,11}$/;
/// A harness's own session id, which a link without a harness is resolved by (acpmux matches a
/// bare id against `agentSessionId`).
const SESSION_ID = /^(?!\.+$)[A-Za-z0-9._:-]{1,256}$/;
/// The opaque id of a public link (`?id=aid-...`), which acpmux reads only where it holds the key
/// (opaque_agent_id.rs); elsewhere it resolves nothing and the link opens its web page.
const OPAQUE_ID = /^aid-[0-9a-f]{20}$/;
const AMP_RE = /&amp;/g;
const DIGITS_ONLY_RE = /^\d+$/;

function parseAgentLinkQuery(rawQuery: string): { harness: string | null; session: string | null; opaque: boolean } {
  if (!rawQuery) return { harness: null, session: null, opaque: false };
  if (rawQuery.includes("%") || rawQuery.includes("+")) {
    const params = new URLSearchParams(rawQuery.includes("&amp;") ? rawQuery.replace(AMP_RE, "&") : rawQuery);
    const ids = params.getAll("id");
    return {
      harness: params.get("harness"),
      session: params.get("session"),
      opaque: ids.length === 1 && OPAQUE_ID.test(ids[0] ?? ""),
    };
  }
  let harness: string | null = null;
  let session: string | null = null;
  let idCount = 0;
  let firstId = "";
  const len = rawQuery.length;
  let pos = 0;
  while (pos <= len) {
    const amp = rawQuery.indexOf("&", pos);
    const segEnd = amp < 0 ? len : amp;
    if (segEnd > pos) {
      const eq = rawQuery.indexOf("=", pos);
      const keyEnd = eq >= 0 && eq < segEnd ? eq : segEnd;
      const keyLen = keyEnd - pos;
      if (keyLen === 7 && harness === null && rawQuery.startsWith("harness", pos)) {
        harness = eq >= 0 && eq < segEnd ? rawQuery.slice(eq + 1, segEnd) : "";
      } else if (keyLen === 7 && session === null && rawQuery.startsWith("session", pos)) {
        session = eq >= 0 && eq < segEnd ? rawQuery.slice(eq + 1, segEnd) : "";
      } else if (keyLen === 2 && rawQuery.startsWith("id", pos)) {
        idCount += 1;
        if (idCount === 1) firstId = eq >= 0 && eq < segEnd ? rawQuery.slice(eq + 1, segEnd) : "";
      }
    }
    if (amp < 0) break;
    pos = rawQuery.startsWith("amp;", amp + 1) ? amp + 5 : amp + 1;
  }
  return { harness, session, opaque: idCount === 1 && OPAQUE_ID.test(firstId) };
}

/// The agent reference `text` (a code span's content) is, or undefined.
export function agentRef(text: string): AgentRef | undefined {
  if (!text.includes("/")) return undefined;
  const value = text.trim();
  if (value.length > 2048) return undefined;
  const web = WEB_LINK.exec(value);
  if (web) {
    const href = safeHref(value);
    if (!href) return undefined;
    const { harness, session, opaque } = parseAgentLinkQuery(web[1] ?? "");
    // A link with its harness is acpmux's to read whole (agent_link.rs); one that names only the
    // session (`?host=&session=`, as lanes print them) is resolved by the session's id. An opaque
    // `?id=` link goes to acpmux whole too.
    const query = (harness && session) || opaque ? value : session && SESSION_ID.test(session) ? session : undefined;
    return { kind: "link", href, ...(query && { query }) };
  }
  if (NATIVE_LINK.test(value)) {
    const href = appHref(value);
    return href ? { kind: "link", href, query: value } : undefined;
  }
  if (!NAME_REF.test(value)) return undefined;
  const slash = value.indexOf("/");
  const host = value.slice(0, slash);
  const name = value.slice(slash + 1);
  // A fraction or a date (`3/4`, `10/31`), and a file (`src/app.ts`), name no session.
  if (DIGITS_ONLY_RE.test(host) && DIGITS_ONLY_RE.test(name)) return undefined;
  if (FILE_EXT.test(name)) return undefined;
  return { kind: "name", query: value };
}

/// The session `_acpmux/resolve`'s reply names (its first match), or null.
export function resolvedTarget(reply: unknown): SessionRefTarget | null {
  const session = (reply as { session?: unknown } | null)?.session as Record<string, unknown> | null | undefined;
  const id = session?.sessionId;
  if (typeof id !== "string" || !id) return null;
  const str = (value: unknown) => (typeof value === "string" && value ? value : undefined);
  const name = str(session?.name);
  const host = str(session?.host);
  const harness = str(session?.harness);
  return { sessionId: id, ...(name && { name }), ...(host && { host }), ...(harness && { harness }) };
}

type Resolver = (query: string) => Promise<unknown>;

/// How many answers are kept; the oldest go first.
const MAX_KNOWN = 2_000;
const known = new Map<string, SessionRefTarget | null>();
/// When each "no session" answer came. A miss is asked again once it is older than its backoff
/// window (`MISS_KEPT_MS` on first miss, doubling up to `MISS_MAX_KEPT_MS`): a peer's list not
/// mirrored yet, or a machine not connected yet, answers later (Leo, 2026-11-07, on a sender chip:
/// "it just never ever loaded the thing in the first place") without re-probing permanent non-session
/// code spans (`org/repo`, `dir/subdir`) every few seconds.
const missedAt = new Map<string, number>();
const missCounts = new Map<string, number>();
export const MISS_KEPT_MS = 60_000;
export const MISS_MAX_KEPT_MS = 10 * 60_000;
const pending = new Map<string, Promise<SessionRefTarget | null>>();
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}
let resolver: Resolver | undefined;
/// Lowercased machine/peer names the connected daemon knows (`local`, this Mac, peers, session
/// hosts). Undefined until published so unit tests and environments without host metadata keep
/// speculative `HOST/NAME` resolution enabled.
let knownHosts: ReadonlySet<string> | undefined;

/// The label acpmux puts after a sender that named itself (`hub/inbox.rs` `display_sender`): who sent
/// it is unverified, but the chat it names is still the one to look up.
const SELF_DECLARED = / \(self-declared, unauthenticated\)$/;

/// The reference a sender's displayed name stands for: the name without acpmux's self-declared
/// label. Looked up with the label, no chat ever matched, and every click said it could not be found.
export function senderRef(name: string): string {
  return name.trim().replace(SELF_DECLARED, "").trim();
}

/// Sets how a reference is resolved (App.tsx: `_acpmux/resolve` through the page's client).
/// Without one nothing resolves, and links open their web page.
export function setSessionRefResolver(next: Resolver | undefined): void {
  resolver = next;
}

/// Whether references can resolve here at all.
export function sessionRefsResolve(): boolean {
  return resolver !== undefined;
}

/// Records the machine and peer names this daemon can resolve `HOST/NAME` refs against. When new
/// hosts appear (e.g. a peer connects), cached misses for those hosts are cleared and subscribers
/// notified so visible chips resolve at once.
export function setKnownSessionRefHosts(hosts: Iterable<string> | undefined): void {
  if (hosts === undefined) {
    if (knownHosts === undefined) return;
    knownHosts = undefined;
    notifyListeners();
    return;
  }
  const next = new Set<string>();
  for (const host of hosts) {
    const trimmed = host.trim().toLowerCase();
    if (trimmed) next.add(trimmed);
  }
  if (knownHosts !== undefined && knownHosts.size === next.size) {
    let same = true;
    for (const host of next) {
      if (!knownHosts.has(host)) {
        same = false;
        break;
      }
    }
    if (same) return;
  }
  const added = new Set<string>();
  if (knownHosts !== undefined) {
    for (const host of next) {
      if (!knownHosts.has(host)) added.add(host);
    }
  }
  knownHosts = next;
  if (added.size > 0) {
    for (const [query, value] of known) {
      if (value !== null) continue;
      const slash = query.indexOf("/");
      if (slash > 0 && added.has(query.slice(0, slash).toLowerCase())) {
        known.delete(query);
        missedAt.delete(query);
        missCounts.delete(query);
      }
    }
  }
  notifyListeners();
}

/// Whether speculative idle resolution of a `HOST/NAME` inline code span is worthwhile: skips
/// non-host prefixes (`org/repo`, `dir/subdir`, `origin/branch`) once the daemon's host set is known.
export function canSpeculateNameRef(query: string): boolean {
  if (knownHosts === undefined) return true;
  const slash = query.indexOf("/");
  if (slash <= 0) return false;
  return knownHosts.has(query.slice(0, slash).toLowerCase());
}

function missKeptMs(query: string): number {
  const count = missCounts.get(query) ?? 1;
  const shift = Math.min(Math.max(0, count - 1), 10);
  return Math.min(MISS_KEPT_MS * (1 << shift), MISS_MAX_KEPT_MS);
}

/// What `query` resolved to: its session, null for none, undefined before it was asked.
export function knownSessionRef(query: string): SessionRefTarget | null | undefined {
  forgetStaleMiss(query);
  if (!known.has(query)) return undefined;
  const hit = known.get(query)!;
  known.delete(query);
  known.set(query, hit);
  return hit;
}

function forgetStaleMiss(query: string): void {
  const at = missedAt.get(query);
  if (at === undefined || Date.now() - at < missKeptMs(query)) return;
  missedAt.delete(query);
  known.delete(query);
}

/// Resolves `query` once; later calls share the answer. A failed ask (not found, refused, no
/// daemon) is an answer: no session, for `MISS_KEPT_MS` (backing off on repeat misses).
export function resolveSessionRef(query: string): Promise<SessionRefTarget | null> {
  forgetStaleMiss(query);
  if (known.has(query)) {
    const hit = known.get(query)!;
    known.delete(query);
    known.set(query, hit);
    return Promise.resolve(hit);
  }
  const inFlight = pending.get(query);
  if (inFlight) return inFlight;
  if (!resolver) return Promise.resolve(null);
  const ask = resolver(query)
    .then(resolvedTarget, () => null)
    .then((target) => {
      pending.delete(query);
      if (known.size >= MAX_KNOWN) {
        const oldest = known.keys().next().value!;
        known.delete(oldest);
        missedAt.delete(oldest);
        missCounts.delete(oldest);
      }
      known.set(query, target);
      if (target) {
        missedAt.delete(query);
        missCounts.delete(query);
      } else {
        missedAt.set(query, Date.now());
        missCounts.set(query, (missCounts.get(query) ?? 0) + 1);
      }
      notifyListeners();
      return target;
    });
  pending.set(query, ask);
  return ask;
}

export function subscribeSessionRefs(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// Forgets every answer (tests).
export function resetSessionRefs(): void {
  known.clear();
  missedAt.clear();
  missCounts.clear();
  pending.clear();
  knownHosts = undefined;
}

/// How long a name waits for an idle moment before it is resolved anyway.
export const NAME_RESOLVE_IDLE_MS = 1500;

/// Runs `run` once the page is idle (pausing while parked/hidden); returns its cancel.
export function whenIdle(run: () => void): () => void {
  const scope = globalThis as {
    requestIdleCallback?: (cb: () => void, opts?: { timeout: number }) => number;
    cancelIdleCallback?: (handle: number) => void;
  };
  let cancelled = false;
  let idleHandle: number | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let stopVisibility: (() => void) | undefined;
  const clearPending = () => {
    if (idleHandle !== undefined) {
      scope.cancelIdleCallback?.(idleHandle);
      idleHandle = undefined;
    }
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };
  const fire = () => {
    idleHandle = undefined;
    timer = undefined;
    if (cancelled || isPageHidden()) return;
    stopVisibility?.();
    stopVisibility = undefined;
    run();
  };
  const arm = () => {
    if (cancelled || idleHandle !== undefined || timer !== undefined || isPageHidden()) return;
    if (scope.requestIdleCallback && scope.cancelIdleCallback) {
      idleHandle = scope.requestIdleCallback(fire, { timeout: NAME_RESOLVE_IDLE_MS });
    } else {
      timer = setTimeout(fire, 50);
    }
  };
  stopVisibility = onPageVisibilityChange((hidden) => {
    if (cancelled) return;
    if (hidden) clearPending();
    else arm();
  });
  arm();
  return () => {
    cancelled = true;
    clearPending();
    stopVisibility?.();
    stopVisibility = undefined;
  };
}
