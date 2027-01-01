// The pane's session list comes in keyset pages (cx-2lv1k). `_acpmux/watch` with `limit` answers the newest sessions and a `nextCursor`;
// `_acpmux/sessions` with that cursor answers the next page. The first page draws the pane and opens its chat,
// then the pane follows changes from its cursor (`session-list-follow-v1`). Later pages are read only when something
// asks for every chat (`wantAllSessions`: the composer's @ chat search). Read at every mount, each pane cost
// about 1 MB at 10,000 sessions (Leo, 2026-11-04: "never ... acceptable ... linear time growth degradation").
// All Chats pages itself (`chats.page`); a missing chat is asked by `_acpmux/resolve`.
// A daemon that ignores `limit` answers the whole list with no cursor, or (past its largest reply) its first rows and a cursor.

import { translate } from "./i18n";
import { sameJson, sameJsonObjectsWithoutKey } from "../../sameJson";

/** Sessions per reply, first page and later ones. */
export const SESSION_PAGE = 200;

/**
 * Every top-level session summary field read by `sessionEntry()` (`sessionList.ts`) and
 * `direct.ts` list lookups / `seedListedSummary()`. Passed to `_acpmux/watch` and
 * `_acpmux/sessions` so acpmux projects away heavy unused blobs (`mcpServers`, `tools`,
 * `enforcement`, `sessionReceipt`, `models`, `modes`, `configOptions`, `commands`,
 * `usageLimits`, `close`, `heldMessages`, `bgWaits`, `timeBreakdown`, `contextBreakdown`, etc.).
 */
export const SESSION_LIST_FIELDS: readonly string[] = [
  "sessionId",
  "qualifiedSessionId",
  "displayName",
  "formerNames",
  "icon",
  "title",
  "titleSource",
  "name",
  "harness",
  "family",
  "agentSessionId",
  "status",
  "state",
  "currentModeId",
  "model",
  "effort",
  "pendingEffort",
  "cwd",
  "updatedAt",
  "activityAt",
  "createdAt",
  "lastSeq",
  "transcriptSeq",
  "pendingPermissions",
  "unread",
  "unreadTurns",
  "seenSeq",
  "indicator",
  "host",
  "peer",
  "where",
  "hostKind",
  "stale",
  "branch",
  "gitBranch",
  "worktree",
  "pinned",
  "archived",
  "side",
  "tags",
  "pullRequest",
  "pullRequests",
  "preview",
  "coldArchive",
  "lastMessage",
  "parentId",
  "spawnedBy",
  "startedBy",
  "shortName",
  "lane",
  "queued",
  "waitsForSlot",
  "turn",
  "waitingOn",
  "waitingPrompt",
  "forkSeq",
  "forksAnyTurn",
  "turnCount",
  "lastPrompt",
  "inputSince",
  "lastTurn",
  "lifecycleReceipt",
  "retry",
  "retryDeciding",
  "capacityWait",
  "approvedPlan",
  "usageStats",
  "autoSession",
  "watching",
  "workingBelow",
  "hasDraft",
];
/** Later pages one list reads at most (a million sessions) before reading the whole list instead. */
const MAX_PAGES = 5000;
/** Retries of a later page that failed for another reason, from the same cursor, before reading the whole list. */
const PAGE_RETRIES = 3;
/** Wait before retrying a failed page when acpmux names none. */
const PAGE_RETRY_MS = 500;
/** Longest wait a refusal's `retryAfterMs` is followed for. */
const MAX_PAGE_RETRY_MS = 10_000;

/** acpmux's reply to a read past its pace (`list.paced`): the page is asked again after `retryAfterMs`, from the same cursor,
 * while this list is current. Read whole instead, each paced page cost the whole list: 31 MB replies about seven times a
 * minute on one Mac (2026-11-11: "im at 100% cpu rn"). */
function paced(error: unknown): boolean {
  const data = (error as { data?: { reason?: unknown; retryable?: unknown } } | undefined)?.data;
  return data?.reason === "list.paced" || data?.retryable === true;
}

/** Wait before asking a page again after `error`: acpmux's `retryAfterMs`, else a default. */
function retryWait(error: unknown): number {
  const data = (error as { data?: { retryAfterMs?: unknown } } | undefined)?.data;
  const ms = Number(data?.retryAfterMs);
  return Number.isFinite(ms) && ms > 0 ? Math.min(ms, MAX_PAGE_RETRY_MS) : PAGE_RETRY_MS;
}

type Request = (method: string, params: Record<string, unknown>) => Promise<any>;
type Summary = { sessionId: string } & Record<string, any>;

/** A protocol failure with localized user text; the wire log keeps the detail. */
export class SessionPageError extends Error {
  constructor(readonly detail: string) {
    super(translate("error.connectFailed"));
    this.name = "SessionPageError";
  }
}

/** A page; a first page also starts the list, whose later pages end when a newer list starts.
 * `tab`: the session a remote machine's daemon attached as the tab's own (RemoteAcpmuxWire `tabSessionId`). */
export type SessionPage<S extends Summary> = { sessions: S[]; next?: string; run?: number; tab?: string };

/** `initialize` capability of an acpmux that stamps `listSeq` and follows a watch from `afterSeq` (acpmux hub/row_log.rs). */
export const LIST_FOLLOW_CAPABILITY = "session-list-follow-v1";

/** `initialize` capability of an acpmux that answers `_acpmux/usage`: each chat's `usageStats` only, `unchanged` while
 *  the client's digest is current (acpmux hub/usage_answer.rs). */
export const USAGE_CAPABILITY = "session-usage-v1";

/** A list position: the daemon run's `listEpoch` and a `listSeq` in it. */
type Cursor = { epoch: string; seq: number };

/** The position a list reply is current to, when acpmux names one. */
function cursorOf(reply: any): Cursor | undefined {
  const seq = reply?.listSeq;
  const epoch = reply?.listEpoch;
  return typeof epoch === "string" && Number.isSafeInteger(seq) && seq >= 0 ? { epoch, seq } : undefined;
}

/** The list held per daemon connection (`SessionPager.share`): rows, the cursor they are current to, and the next page
 *  when they are not the whole list. Kept for the page's life per connection identity, so a reconnect or new chat follows
 *  from the cursor instead of rereading. A restarted daemon answers the cursor with a reset, which replaces it. */
type HeldList = { rows: Summary[]; cursor: Cursor; more?: string };
const heldLists = new Map<string, HeldList>();

/** Forgets every held list (tests). */
export function forgetHeldLists(): void {
  heldLists.clear();
  allWanted = false;
}

/** Pagers waiting on `wantAllSessions`. */
const wantsAll = new Set<() => void>();

/** Whether anything asked for every chat (`wantAllSessions`): a list read anew afterwards reads its later pages too. */
let allWanted = false;
export function allSessionsWanted(): boolean {
  return allWanted;
}

/** Something needs every chat (the composer's @ chat search): each connected pane reads the later pages once, then follows. */
export function wantAllSessions(): void {
  allWanted = true;
  for (const want of wantsAll) want();
}

function peerOf(peer: unknown): string {
  return typeof peer === "string" ? peer : "";
}

function sameSessionKey(a: Summary, b: Summary): boolean {
  return a.sessionId === b.sessionId && peerOf(a.peer) === peerOf(b.peer);
}

function isNaNUpdatedAt(session: Summary): boolean {
  return typeof session.updatedAt === "number" && Number.isNaN(session.updatedAt);
}

function mergeNewestFirst<S extends Summary>(kept: S[], incoming: S[], keptSorted: boolean): S[] {
  if (incoming.length === 0) return keptSorted ? kept : kept.sort(newestFirst);
  let incomingNaN = false;
  if (keptSorted) {
    for (let i = 0; i < incoming.length; i += 1) {
      if (isNaNUpdatedAt(incoming[i]!)) {
        incomingNaN = true;
        break;
      }
    }
  }
  if (!keptSorted || incomingNaN || kept.length === 0 || incoming.length * 4 >= kept.length) {
    for (let i = 0; i < incoming.length; i += 1) kept.push(incoming[i]!);
    return kept.sort(newestFirst);
  }
  if (incoming.length > 1) incoming.sort(newestFirst);
  const out: S[] = [];
  let i = 0;
  let j = 0;
  while (i < kept.length && j < incoming.length) {
    const left = kept[i]!;
    const right = incoming[j]!;
    if (newestFirst(left, right) <= 0) {
      out.push(left);
      i += 1;
    } else {
      out.push(right);
      j += 1;
    }
  }
  while (i < kept.length) out.push(kept[i++]!);
  while (j < incoming.length) out.push(incoming[j++]!);
  return out;
}

/** `list` with `row` replacing its copy (same id and peer), newest first as acpmux sorts. */
export function withSession<S extends Summary>(list: readonly S[], row: S): S[] {
  const kept: S[] = [];
  let sorted = !isNaNUpdatedAt(row);
  let prev: S | undefined;
  for (let i = 0; i < list.length; i += 1) {
    const held = list[i]!;
    if (sameSessionKey(held, row)) continue;
    if (sorted && (isNaNUpdatedAt(held) || (prev !== undefined && newestFirst(prev, held) > 0))) sorted = false;
    prev = held;
    kept.push(held);
  }
  if (!sorted) {
    kept.push(row);
    return kept.sort(newestFirst);
  }
  let lo = 0;
  let hi = kept.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (newestFirst(kept[mid]!, row) <= 0) lo = mid + 1;
    else hi = mid;
  }
  kept.splice(lo, 0, row);
  return kept;
}

/** Listens for `wantAllSessions`; the answer stops listening. */
export function onWantAllSessions(want: () => void): () => void {
  wantsAll.add(want);
  return () => wantsAll.delete(want);
}

/** A row a follow names gone: this daemon's own (no `peer`) or a peer's copy. */
const goneKey = (sessionId: string, peer: unknown) => `${sessionId}\u0000${typeof peer === "string" ? peer : ""}`;

/** One shared copy of `modes` and `configOptions` per distinct shape. Most chats share their harness's, but each wire row
 *  is its own copy: 3,000 chats held about 0.7 MB of duplicates (bench/sim-ladder.bench.ts, chats heap). Bounded with O(1)
 *  LRU eviction so recent shapes stay deduplicated without unbounded growth. Rows are never mutated, so sharing is safe. */
export const MAX_SHARED_SHAPES = 64;
const sharedShapes = new Map<string, unknown>();

export function sharedShapesCacheSizeForTest(): number {
  return sharedShapes.size;
}

export function resetSharedShapesCacheForTest(): void {
  sharedShapes.clear();
}

function shared(value: unknown): unknown {
  if (value === null || typeof value !== "object") return value;
  const key = JSON.stringify(value);
  const held = sharedShapes.get(key);
  if (held !== undefined) {
    sharedShapes.delete(key);
    sharedShapes.set(key, held);
    return held;
  }
  if (sharedShapes.size >= MAX_SHARED_SHAPES) {
    const oldest = sharedShapes.keys().next().value;
    if (oldest !== undefined) sharedShapes.delete(oldest);
  }
  sharedShapes.set(key, value);
  return value;
}

/** `session` with its `modes` and `configOptions` replaced by the shared copies. */
export function withSharedShapes<S extends Summary>(session: S): S {
  const row: Summary = session;
  if (row.modes !== undefined) row.modes = shared(row.modes);
  if (row.configOptions !== undefined) row.configOptions = shared(row.configOptions);
  return session;
}

function pageOf<S extends Summary>(reply: any): SessionPage<S> {
  const rawSessions = Array.isArray(reply?.sessions) ? reply.sessions : [];
  const sessions: S[] = [];
  for (let i = 0; i < rawSessions.length; i += 1) {
    const session = rawSessions[i];
    if (typeof session?.sessionId === "string" && session.sessionId !== "") {
      sessions.push(withSharedShapes(session as S));
    }
  }
  // A page may have no usable rows yet still continue: the cursor belongs to the daemon's page, not what the client shows.
  const next = typeof reply?.nextCursor === "string" ? reply.nextCursor : undefined;
  const tab = typeof reply?.tabSessionId === "string" && reply.tabSessionId ? reply.tabSessionId : undefined;
  return { sessions, ...(next !== undefined ? { next } : {}), ...(tab ? { tab } : {}) };
}

/**
 * A page of a whole-list read, held to acpmux's own client standard (client.rs `whole_list`): a cursor that is neither
 * string nor null, or a paged reply without `sessions`, is an error, never a short list. An empty page still names the rest.
 */
function wholePageOf<S extends Summary>(reply: any, after?: string): SessionPage<S> {
  const cursor = reply?.nextCursor;
  if (cursor !== undefined && cursor !== null && typeof cursor !== "string")
    throw new SessionPageError(
      // l10n-allow: wire-log detail only; SessionPageError.message is localized
      `acpmux gave the page cursor ${JSON.stringify(cursor)}`,
    );
  if ((after !== undefined || typeof cursor === "string") && !Array.isArray(reply?.sessions))
    throw new SessionPageError(
      // l10n-allow: wire-log detail only; SessionPageError.message is localized
      `the ${after === undefined ? "first page" : `page after cursor ${JSON.stringify(after)}`} lists no sessions`,
    );
  return { sessions: pageOf<S>(reply).sessions, ...(typeof cursor === "string" ? { next: cursor } : {}) };
}
/** `list` in acpmux's order (same array if already sorted): a chat changed or added while later pages came is placed as a whole read would. */
export function inNewestOrder<S extends Summary>(list: S[]): S[] {
  for (let index = 1; index < list.length; index += 1)
    if (newestFirst(list[index - 1]!, list[index]!) > 0) return [...list].sort(newestFirst);
  return list;
}

/** acpmux's order (hub/session_pages.rs `sort_session_summaries`): newest first, then `sessionId`, then `peer`, own row (no `peer`) first. */
function newestFirst(a: Summary, b: Summary): number {
  const ua = typeof a.updatedAt === "number" ? a.updatedAt : 0;
  const ub = typeof b.updatedAt === "number" ? b.updatedAt : 0;
  const diff = ub - ua;
  if (diff) return diff;
  if (a.sessionId !== b.sessionId) return a.sessionId < b.sessionId ? -1 : 1;
  const pa = typeof a.peer === "string" ? a.peer : undefined;
  const pb = typeof b.peer === "string" ? b.peer : undefined;
  return pa === pb ? 0 : pa === undefined ? -1 : pb === undefined ? 1 : pa < pb ? -1 : 1;
}

/**
 * Reads the session list a page at a time. Starting a list again (reconnect, lagged watch) or `stop` ends the earlier pages.
 * Every `session_changed` during loading is remembered: a page read earlier is older, so `settle` lays changes over the
 * pages, and `rest` never adds a session already held or purged meanwhile. Once whole (`done`) the changes are dropped
 * and the pane's own list takes over. Kept for the client's life, `purged` and `changed` grew one entry per closed or
 * changed chat (test/state-growth.test.ts, session-churn).
 */
export class SessionPager<S extends Summary> {
  private run = 0;
  private loading = false;
  /** Whole-list reads in flight (`settledWhole`): changes are kept until each lands and settles. */
  private wholeReads = 0;
  private purged = new Set<string>();
  private changed = new Map<string, S>();
  /** The `listSeq` of each kept change (`changedSession`, `purgedSession`). */
  private changedAt = new Map<string, number>();
  /**
   * The session list as a row log (acpmux hub/row_log.rs, Leo, 2026-11-12: "it's unacceptable to be having so many of these
   * connectivity issues"). `follows`: acpmux has `LIST_FOLLOW_CAPABILITY`. `cursor`: highest `listSeq` of a whole list, kept
   * across reconnects so a reconnect or lag asks only rows changed since (`first`). `reading`: position of the list being read;
   * it becomes the cursor once whole (`done`). `listedAt`: position the held list is current to; a lower notice is stale (`fresh`).
   */
  follows = false;
  /** acpmux has `USAGE_CAPABILITY`: `usage` asks it alone, not every page. */
  usageAlone = false;
  /** Last `_acpmux/usage` answer and its digest, sent on the next ask (`usage`). */
  private usageHeld?: { digest: string; usage: Map<string, unknown> };
  private cursor?: Cursor;
  private reading?: Cursor;
  private listedAt = 0;
  /** Some notices were deliberately deferred, so no cursor describes the held rows. */
  private missedChanges = false;
  private invalidations = 0;
  private readInvalidations = 0;
  /** Connection identity the held list is kept under (`share`, `heldLists`). */
  private key?: string;
  /** Next page while the rows held are only the first page: read when something asks for every chat (`later`). */
  private more?: string;

  /**
   * Peer batch rows (`_acpmux/peer_rows_changed`, acpmux hub/list_guard.rs `send_remote_batch`) not yet held by any read:
   * the position before the first (`after`) and the last (`through`). acpmux sends batches instead of a `session_changed` per
   * row only to a client whose `initialize` asked (`peerRowBatches`): a peer's 400 rows were 400 notices ahead of every reply.
   * The cursor stays at most `after` until a read holds them, so a follow reads them.
   */
  private owed?: { after: number; through: number; epoch?: string };

  /** `held`: rows the client holds, which a follow lays changes over. `readOwed`: requests a list read (`first`) when peer
   *  batch rows are owed and no read is out. */
  constructor(
    private readonly request: Request,
    private readonly held: () => S[] = () => [],
    private readonly readOwed: () => void = () => {},
  ) {}

  /** One peer's rows changed at once (`_acpmux/peer_rows_changed {afterSeq, listSeq}`): read with the next follow.
   *  Without positions it still asks for a read. */
  peerRowsChanged(afterSeq: unknown, listSeq: unknown): void {
    if (
      typeof afterSeq === "number" &&
      Number.isSafeInteger(afterSeq) &&
      typeof listSeq === "number" &&
      Number.isSafeInteger(listSeq)
    ) {
      // Positions belong to the daemon run being read (`listEpoch`): the list being read, else the held one.
      const epoch = this.reading?.epoch ?? this.cursor?.epoch;
      this.owed =
        this.owed && this.owed.epoch === epoch
          ? { after: Math.min(this.owed.after, afterSeq), through: Math.max(this.owed.through, listSeq), epoch }
          : { after: afterSeq, through: listSeq, epoch };
      this.keepBelowOwed();
    }
    if (!this.loading) this.readOwed();
  }

  /** Keeps the cursor and the reading position at most the owed rows' `after`. */
  private keepBelowOwed(): void {
    const owed = this.owed;
    if (!owed) return;
    if (this.cursor && this.cursor.seq > owed.after) this.cursor = { ...this.cursor, seq: owed.after };
    if (this.reading && this.reading.seq > owed.after) this.reading = { ...this.reading, seq: owed.after };
  }

  /** A reply current to `seq` of a read after `from` (0: whole list) holds the owed rows up to `seq` if it started at or below
   *  them; none are owed once it reaches the last. A reply of another daemon run (`epoch`) owes none: that run's rows and
   *  positions are gone and the list is read anew. Before, its lower positions never reached the batch's last row, so every
   *  settled list asked for another read and the agent page reread at idle (renderer 0.36-0.56 % of a core, acpmux 11-13
   *  context switches a second, against 0.017 % and 0.2 before #46563). */
  private readOwedTo(from: number, seq: number, epoch: string): void {
    const owed = this.owed;
    if (!owed) return;
    if (owed.epoch !== undefined && owed.epoch !== epoch) {
      this.owed = undefined;
      return;
    }
    if (from > owed.after) return;
    const after = Math.max(owed.after, seq);
    this.owed = after < owed.through ? { after, through: owed.through, epoch } : undefined;
  }

  /** Keeps this pager's list under `key`, the daemon connection: a pager of the same connection with no cursor follows from it. */
  share(key: string): void {
    this.key = key;
  }

  /** Whether the rows held are the whole list: no later page waits (`later`). */
  get holdsAll(): boolean {
    return this.more === undefined;
  }

  /** Whether the host relay accepts `fields` on `_acpmux/watch` and `_acpmux/sessions`. */
  private projectFields = true;
  /** The watch is paused (`pause`) until the next `first`. */
  private pausedWatch = false;

  /** Sends `_acpmux/watch` with server-side `fields` projection, falling back once if an older relay refuses `fields`. */
  private async requestWatch(params: {
    enabled: boolean;
    limit: number;
    afterSeq?: number;
    listEpoch?: string;
  }): Promise<any> {
    if (!this.projectFields) return this.request("_acpmux/watch", params);
    try {
      return await this.request("_acpmux/watch", { ...params, fields: SESSION_LIST_FIELDS });
    } catch (error) {
      if (!fieldsRefused(error)) throw error;
      this.projectFields = false;
      return this.request("_acpmux/watch", params);
    }
  }

  /** Sends `_acpmux/sessions` with server-side `fields` projection, falling back once if an older relay refuses `fields`. */
  private async requestSessions(
    params: { limit: number; cursor?: string; usage?: true },
    fields: readonly string[],
  ): Promise<any> {
    if (!this.projectFields) return this.request("_acpmux/sessions", params);
    try {
      return await this.request("_acpmux/sessions", { ...params, fields });
    } catch (error) {
      if (!fieldsRefused(error)) throw error;
      this.projectFields = false;
      return this.request("_acpmux/sessions", params);
    }
  }
  /** The in-flight request that turned the watch off: every `first` waits for it, so acpmux turns the watch on after the pause. */
  private pauseOut?: Promise<unknown>;

  /** Whether the watch is paused: acpmux sends no other chat's change until the next `first`. */
  get paused(): boolean {
    return this.pausedWatch;
  }

  /**
   * A hidden page stops hearing the list: `_acpmux/watch {enabled: false}` is acpmux's per-connection pause (server/interest.rs
   * `set_watching`), so no other chat's change is sent, decoded or logged while hidden. This connection's attached chats are
   * still told. Held rows and cursor stay; notices that still arrive neither move nor invalidate it, so the next `first` follows
   * from it with one read of rows changed while hidden. Before, every hidden pane took each change of 3,761 chats (sim-ladder
   * `--churn-hidden`). Not while a list is being read. `limit: 1`: an acpmux that answers the pause with the list sends one
   * row. True when this paused it.
   */
  pause(): boolean {
    if (this.pausedWatch || this.loading || this.wholeReads > 0) return false;
    this.pausedWatch = true;
    const out: Promise<unknown> = this.request("_acpmux/watch", { enabled: false, limit: 1 })
      .catch(() => undefined)
      .then(() => {
        if (this.pauseOut === out) this.pauseOut = undefined;
      });
    this.pauseOut = out;
    return true;
  }

  /** A hidden page discarded a notice; the next read must reset even if later notices arrive. */
  invalidate(): void {
    this.missedChanges = true;
    this.invalidations += 1;
    this.cursor = undefined;
    this.reading = undefined;
    if (this.key) heldLists.delete(this.key);
  }

  /** Turns the watch on and answers its first page, or undefined if a newer list started. With a cursor (`follows`) it
   *  answers the held rows with every change since laid over them, as one whole page; a cursor acpmux cannot follow gets
   *  the first page (`reset`). */
  async first(): Promise<SessionPage<S> | undefined> {
    const run = ++this.run;
    // A pause still out goes first: this watch re-enables the list after it. The cursor stays until this read takes the notices over (`loading`).
    const pauseOut = this.pauseOut;
    if (pauseOut) {
      await pauseOut;
      if (run !== this.run) return undefined;
    }
    this.pausedWatch = false;
    this.purged.clear();
    this.changed.clear();
    this.changedAt.clear();
    this.loading = true;
    this.reading = undefined;
    // Positions restart on another daemon run: until the reply says where the list is, every notice is kept (older ones dropped then, `listedFrom`).
    this.listedAt = 0;
    let from = this.follows && !this.missedChanges ? this.cursor : undefined;
    // A new client of a connection read before (reconnect): follow the kept list from its cursor, never reread.
    const kept = this.follows && !this.missedChanges && !from && this.key ? heldLists.get(this.key) : undefined;
    this.readInvalidations = this.invalidations;
    if (kept) {
      from = kept.cursor;
      this.more = kept.more;
    }
    // Position the in-flight follow reads after, for owed peer rows (`readOwedTo`).
    let asked = from?.seq ?? 0;
    const params = from ? { enabled: true, afterSeq: from.seq, listEpoch: from.epoch } : {};
    let reply = await this.requestWatch({ enabled: true, limit: SESSION_PAGE, ...params });
    if (run !== this.run) return undefined;
    if (reply?.follow !== true) return this.reset(reply, run);
    let list = kept ? (kept.rows as S[]) : this.held();
    for (;;) {
      list = this.applyFollow(list, reply);
      this.listedFrom(reply, asked);
      const at = cursorOf(reply);
      if (reply.more !== true || at === undefined) break;
      // A reply that says more but leaves the cursor unmoved would be asked forever; its rows are laid over the list and the next lag or reconnect reads on.
      if (at.seq <= asked) break;
      asked = at.seq;
      reply = await this.requestWatch({
        enabled: true,
        limit: SESSION_PAGE,
        afterSeq: at.seq,
        listEpoch: at.epoch,
      });
      if (run !== this.run) return undefined;
      // acpmux cannot follow from this position (it restarted): use its first page.
      if (reply?.follow !== true) return this.reset(reply, run);
    }
    return { sessions: list, run };
  }

  /** A list read anew (no cursor, or one acpmux could not follow): its first page; later pages are read only on request (`later`). */
  private reset(reply: any, run: number): SessionPage<S> {
    this.listedFrom(reply);
    const page = pageOf<S>(reply);
    this.more = page.next;
    return { ...page, run };
  }

  /** `list` with a follow's rows replacing or added to held ones and its `gone` rows removed, newest first. */
  private applyFollow(list: S[], reply: any): S[] {
    const rows = pageOf<S>(reply).sessions;
    const rawGone = Array.isArray(reply?.gone) ? reply.gone : [];
    const gone = new Set<string>();
    const touchedIds = new Set<string>();
    for (let i = 0; i < rawGone.length; i += 1) {
      const row = rawGone[i];
      if (typeof row?.sessionId !== "string") continue;
      touchedIds.add(row.sessionId);
      gone.add(goneKey(row.sessionId, row.peer));
    }
    if (rows.length === 0 && gone.size === 0) return list;
    // A row is its id plus its peer: a local chat and a peer's chat of the same id are two rows.
    const changed = new Set<string>();
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      touchedIds.add(row.sessionId);
      changed.add(goneKey(row.sessionId, row.peer));
    }
    const kept: S[] = [];
    let sorted = true;
    let prev: S | undefined;
    for (let i = 0; i < list.length; i += 1) {
      const row = list[i]!;
      if (touchedIds.has(row.sessionId)) {
        const key = goneKey(row.sessionId, row.peer);
        if (changed.has(key) || gone.has(key)) continue;
      }
      if (sorted && (isNaNUpdatedAt(row) || (prev !== undefined && newestFirst(prev, row) > 0))) sorted = false;
      prev = row;
      kept.push(row);
    }
    return mergeNewestFirst(kept, rows, sorted);
  }

  /** A list reply current to its `listSeq`. A change kept while the list was out with a lower position is already in it, so it is dropped. `asked`: the position a follow read after (a whole list holds every row). */
  private listedFrom(reply: any, asked = 0): void {
    // A list read anew replaces held rows; until it is whole there is nothing to follow from.
    if (reply?.follow !== true) this.cursor = undefined;
    const at = cursorOf(reply);
    if (!at) return;
    this.readOwedTo(reply?.follow === true ? asked : 0, at.seq, at.epoch);
    this.listedAt = at.seq;
    let seq = at.seq;
    for (const [sessionId, changedAt] of this.changedAt) {
      if (changedAt >= at.seq) {
        seq = Math.max(seq, changedAt);
        continue;
      }
      this.changed.delete(sessionId);
      this.purged.delete(sessionId);
      this.changedAt.delete(sessionId);
    }
    this.reading = { epoch: at.epoch, seq };
    this.keepBelowOwed();
  }

  /**
   * Whether a `session_changed` at `listSeq` may replace the held row: not if its position is lower
   * than the list the row came with. A newer one moves the cursor of a whole list. A notice with no
   * position (older acpmux) always may.
   */
  fresh(listSeq: unknown): boolean {
    if (typeof listSeq !== "number" || !Number.isSafeInteger(listSeq)) return true;
    if (listSeq < this.listedAt) return false;
    // Paused, the cursor stays where the page stopped hearing the list; a notice still arriving (an attached chat's) is newer than unheard rows.
    if (this.pausedWatch) return true;
    if (this.cursor && !this.loading && listSeq > this.cursor.seq) this.cursor = { ...this.cursor, seq: listSeq };
    if (this.reading && listSeq > this.reading.seq) this.reading = { ...this.reading, seq: listSeq };
    this.keepBelowOwed();
    return true;
  }

  /**
   * The whole list, for a decision that cannot wait for pages: watch without a `limit`, as every host
   * answers it (a remote pane's host never pages). A list past acpmux's largest reply comes as first
   * rows plus a `nextCursor`; `_acpmux/sessions` reads the rest.
   */
  async whole(): Promise<S[]> {
    const reply = await this.pacedRequest("_acpmux/watch", { enabled: true });
    let page = wholePageOf<S>(reply);
    this.listedFrom(reply);
    const sessions = page.sessions;
    const seen = new Set<string>();
    for (let next = page.next; next !== undefined; next = page.next) {
      if (seen.has(next))
        throw new SessionPageError(
          // l10n-allow: diagnostic detail is wire-log only; SessionPageError.message is localized
          `acpmux gave the page cursor ${JSON.stringify(next)} twice`,
        );
      seen.add(next);
      page = wholePageOf<S>(await this.pacedRequest("_acpmux/sessions", { cursor: next }), next);
      for (const session of page.sessions) sessions.push(session);
    }
    // Pages arrive in an order updates do not change (hash order), not newest first.
    return seen.size > 0 ? sessions.sort(newestFirst) : sessions;
  }

  /** `request`, re-asked after acpmux's wait while it paces (`paced`), so a whole-list read resumes from its page. Other failures throw. */
  private async pacedRequest(method: string, params: Record<string, unknown>): Promise<any> {
    for (;;) {
      try {
        return await this.request(method, params);
      } catch (error) {
        if (!paced(error)) throw error;
        await new Promise((resolve) => setTimeout(resolve, retryWait(error)));
      }
    }
  }

  /**
   * The whole list (`whole`) with every change since it was asked laid over it. Changes are kept
   * while it is out even if a newer list finishes (`done`), so a reply landing after a chat closed
   * never revives it.
   */
  async settledWhole(): Promise<S[]> {
    this.wholeReads += 1;
    try {
      return this.settle(await this.whole());
    } finally {
      this.wholeReads -= 1;
      if (this.wholeReads === 0 && !this.loading) this.forget();
    }
  }

  private get tracking(): boolean {
    return this.loading || this.wholeReads > 0;
  }

  private forget(): void {
    this.purged.clear();
    this.changed.clear();
    this.changedAt.clear();
  }

  /** A `session_changed` seen while the list loads, at its `listSeq` if acpmux names one. */
  changedSession(session: S, listSeq?: unknown): void {
    if (!this.tracking) return;
    this.purged.delete(session.sessionId);
    this.changed.set(session.sessionId, session);
    this.noteAt(session.sessionId, listSeq);
  }

  /** A `session_changed` purge seen while the list loads. */
  purgedSession(sessionId: string, listSeq?: unknown): void {
    if (!this.tracking) return;
    this.changed.delete(sessionId);
    this.purged.add(sessionId);
    this.noteAt(sessionId, listSeq);
  }

  private noteAt(sessionId: string, listSeq: unknown): void {
    if (typeof listSeq === "number" && Number.isSafeInteger(listSeq)) this.changedAt.set(sessionId, listSeq);
    else this.changedAt.delete(sessionId);
  }

  /** The list `run` started is whole and settled: its changes are forgotten. A newer list (another `first`) keeps its own. */
  done(run: number | undefined): void {
    if (run === undefined || run !== this.run) return;
    this.loading = false;
    if (this.readInvalidations === this.invalidations) this.missedChanges = false;
    // Held now: a reconnect or lag follows from here. A list with no position (older acpmux) leaves no cursor, so the next is read anew.
    this.cursor = this.missedChanges ? undefined : this.reading;
    this.keepBelowOwed();
    // A whole-list read still out keeps them until it lands (`settledWhole`).
    if (this.wholeReads === 0) this.forget();
    // Peer batch rows that came after this list was read: the next follow reads them.
    if (this.owed) this.readOwed();
    this.keep();
  }

  /** Keeps the held rows and cursor for this page's next client of the connection (`heldLists`): at each settled list, and when the client closes. */
  keep(): void {
    if (!this.key || !this.cursor || this.loading || this.missedChanges) return;
    heldLists.set(this.key, { rows: this.held(), cursor: this.cursor, ...(this.more ? { more: this.more } : {}) });
  }

  /**
   * Reads the pages after the held rows when something asks for every chat (`wantAllSessions`),
   * handing `add` the sessions the client lacks, as `rest` does. True once the list is whole; false
   * when a newer list started, which reads its own.
   */
  async later(held: () => S[], add: (sessions: S[]) => void): Promise<boolean> {
    const next = this.more;
    if (next === undefined) return true;
    const run = this.run;
    // Every notice while pages are out is laid over them, as in `rest`.
    this.loading = true;
    try {
      return await this.rest({ sessions: [], next, run }, held, add);
    } finally {
      if (run === this.run) {
        this.loading = false;
        // A page that fell back to the whole list (`whole`) read the list anew from its position.
        if (!this.missedChanges) this.cursor ??= this.reading;
        if (this.wholeReads === 0) this.forget();
        this.keep();
      }
    }
  }

  /** `list` with every change since the list started laid over it, newest first. */
  settle(list: S[]): S[] {
    const kept: S[] = [];
    let sorted = true;
    let prev: S | undefined;
    for (let i = 0; i < list.length; i += 1) {
      const session = list[i]!;
      if (this.purged.has(session.sessionId) || this.changed.has(session.sessionId)) continue;
      if (sorted && (isNaNUpdatedAt(session) || (prev !== undefined && newestFirst(prev, session) > 0))) sorted = false;
      prev = session;
      kept.push(session);
    }
    const changedSize = this.changed.size;
    let incoming: S[];
    if (changedSize === 0) {
      incoming = EMPTY_SESSIONS as unknown as S[];
    } else if (changedSize === 1) {
      incoming = [this.changed.values().next().value!];
    } else {
      incoming = [];
      for (const session of this.changed.values()) incoming.push(session);
    }
    return mergeNewestFirst(kept, incoming, sorted);
  }

  /**
   * Reads every page after `first`, handing `add` the sessions the pane lacks. False when a newer
   * list replaced `first`'s. A paced page is re-asked from its cursor after acpmux's wait (`paced`);
   * other failures retry `PAGE_RETRIES` times. Still failing, a repeated cursor, or a list past
   * `MAX_PAGES` falls back to the whole list (`whole`); if that fails too, it throws.
   */
  async rest(first: SessionPage<S>, held: () => S[], add: (sessions: S[]) => void): Promise<boolean> {
    const run = first.run;
    let next = first.next;
    const seen = new Set<string>();
    // Index held rows instead of rescanning prior pages. A session_changed during paging is covered by changed/purged.
    const known = new Set<string>();
    const initialHeld = held();
    for (let i = 0; i < initialHeld.length; i += 1) known.add(initialHeld[i]!.sessionId);
    while (next !== undefined) {
      if (run !== this.run) return false;
      let page: SessionPage<S>;
      if (seen.has(next) || seen.size >= MAX_PAGES) page = { sessions: await this.whole() };
      else {
        seen.add(next);
        let read: SessionPage<S> | undefined;
        for (let tries = 0; read === undefined; tries += 1) {
          try {
            read = pageOf<S>(await this.requestSessions({ limit: SESSION_PAGE, cursor: next }, SESSION_LIST_FIELDS));
          } catch (error) {
            if (run !== this.run) return false;
            if (!paced(error) && tries >= PAGE_RETRIES) break;
            await new Promise((resolve) => setTimeout(resolve, retryWait(error)));
            if (run !== this.run) return false;
          }
        }
        page = read ?? { sessions: await this.whole() };
      }
      if (run !== this.run) return false;
      const fresh: S[] = [];
      const pageSessions = page.sessions;
      for (let i = 0; i < pageSessions.length; i += 1) {
        const session = pageSessions[i]!;
        const id = session.sessionId;
        if (!known.has(id) && !this.changed.has(id) && !this.purged.has(id)) fresh.push(session);
      }
      if (fresh.length > 0) {
        // Learn IDs only after filtering, so duplicate session IDs within one page (a local and a peer copy) behave as before.
        for (let i = 0; i < fresh.length; i += 1) known.add(fresh[i]!.sessionId);
        add(fresh);
      }
      next = page.next;
    }
    if (run === this.run) this.more = undefined;
    return true;
  }

  /**
   * Every listed session's `usageStats` as acpmux reads them now, by session id. `usage: true` has
   * acpmux read each chat's harness records first (at most once per 5 s, waiting at most 750 ms);
   * without it a list carries the last pass's stats, or none. Paged like `rest`; a repeated cursor
   * or a list past `MAX_PAGES` ends it with what came.
   */
  async usage(): Promise<Map<string, unknown>> {
    if (this.usageAlone) return this.usageByDigest();
    return this.usagePages();
  }

  /** `usage` read from every page of the list. */
  private async usagePages(): Promise<Map<string, unknown>> {
    const found = new Map<string, unknown>();
    const seen = new Set<string>();
    let cursor: string | undefined;
    do {
      const page = pageOf<S>(
        await this.requestSessions({ usage: true, limit: SESSION_PAGE, ...(cursor ? { cursor } : {}) }, ["usageStats"]),
      );
      for (const session of page.sessions)
        if (session.usageStats !== undefined) found.set(session.sessionId, session.usageStats);
      cursor = page.next;
      if (cursor !== undefined && (seen.has(cursor) || seen.size >= MAX_PAGES)) break;
      if (cursor !== undefined) seen.add(cursor);
    } while (cursor !== undefined);
    return found;
  }

  /**
   * `usage` for an acpmux with `USAGE_CAPABILITY`: one `_acpmux/usage`, costing only the chats that
   * report usage. It sends the held answer's digest; an `unchanged` reply keeps it, so Session Info
   * shown again reads nothing while stats are unchanged. A refusal (host policy predates the method)
   * reads pages from then on; a failed request or a reply without stats (past a reply page) does so
   * this time only.
   */
  private async usageByDigest(): Promise<Map<string, unknown>> {
    const held = this.usageHeld;
    let refused = false;
    const reply: any = await this.request("_acpmux/usage", held ? { known: held.digest } : {}).catch((error) => {
      refused = methodRefused(error);
      return undefined;
    });
    const digest = typeof reply?.digest === "string" ? reply.digest : undefined;
    if (digest && held && reply.unchanged === true && held.digest === digest) return held.usage;
    if (digest && reply.usage && typeof reply.usage === "object") {
      const usage = new Map<string, unknown>();
      const rawUsage = reply.usage as Record<string, unknown>;
      for (const key in rawUsage) {
        if (Object.hasOwn(rawUsage, key)) usage.set(key, rawUsage[key]);
      }
      this.usageHeld = { digest, usage };
      return usage;
    }
    this.usageHeld = undefined;
    if (refused) this.usageAlone = false;
    return this.usagePages();
  }

  /** Ends the pages in flight. */
  stop(): void {
    this.run += 1;
  }
}

const EMPTY_SESSIONS: readonly never[] = Object.freeze([]);

/** Whether two `usageStats` read the same but for when acpmux read them. */
function sameBut(a: unknown, b: unknown): boolean {
  if (typeof a !== "object" || a === null || typeof b !== "object" || b === null) return false;
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  // Own enumerable toJSON would be copied onto `{ ...obj, updatedAt: 0 }` and invoked once.
  const leftOwnToJson = Object.prototype.hasOwnProperty.call(left, "toJSON") && typeof left.toJSON === "function";
  const rightOwnToJson = Object.prototype.hasOwnProperty.call(right, "toJSON") && typeof right.toJSON === "function";
  if (leftOwnToJson || rightOwnToJson) {
    return sameJson({ ...left, updatedAt: 0 }, { ...right, updatedAt: 0 });
  }
  return sameJsonObjectsWithoutKey(left, right, "updatedAt");
}

/**
 * `list` with each session's `usageStats` from `usage` (SessionPager.usage); the same array if
 * none changed. A session keeps held stats when they are newer (a turn's end announced them
 * mid-read) or equal but for `updatedAt`; a session `usage` does not name keeps its own.
 */
export function withUsage<S extends Summary>(list: S[], usage: ReadonlyMap<string, unknown>): S[] {
  if (list.length === 0 || usage.size === 0) return list;
  const at = (stats: unknown) =>
    typeof (stats as { updatedAt?: unknown } | undefined)?.updatedAt === "number"
      ? (stats as { updatedAt: number }).updatedAt
      : -1;
  let next: S[] | undefined;
  for (let i = 0; i < list.length; i += 1) {
    const session = list[i]!;
    const stats = usage.get(session.sessionId);
    if (stats === undefined || at(stats) <= at(session.usageStats) || sameBut(stats, session.usageStats)) {
      if (next) next.push(session);
      continue;
    }
    if (!next) next = list.slice(0, i);
    next.push({ ...session, usageStats: stats });
  }
  return next ?? list;
}

/** Host or acpmux lacks the method: acpmux's unknown method, the host's allowlist, or a remote chat's wire without the relay (as `cloudAgentLogin.ts` `methodMissing`). */
function methodRefused(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  return code === -32601 || code === "transport.method_refused" || code === "remote.unsupported";
}

function fieldsRefused(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  return code === "transport.intent_invalid" || code === -32602 || methodRefused(error);
}
