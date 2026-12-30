// The transcript's one open-state store (docs/design/transcript-motion-model.md, "The owner, and what
// a row may no longer do": "`useDisclosure(key)`: the one open-state store. It gives `open` and
// `toggle`. The list reads the same store for its state signature and its estimate.").
//
// Before, five stores held what the reader opened, each with its own listeners or none: the line
// choices (transcriptDisclosureModel.ts, persisted), the messages opened (incomingOpened.ts), the
// thoughts opened (thoughtChoices.ts), the edited-files cards opened (turnChanges/openStore.ts) and
// the rows' own `runOpen` default. Now every one of them keeps its values here: one listener set, one
// revision, and one record of which rows a change touched (`rowRevision`), which is what the list's
// state signature for a row reads. The line choices keep their persisted map and their links
// (transcriptDisclosureModel.ts); the page-lifetime spaces live in `PageSpace` below. What any row
// shows is unchanged: each space reads and writes exactly what its old store did.
//
// No React here (the hook is useDisclosure.ts), so the estimators (model.ts) import it freely.

const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
let revision = 0;

/// Hears every change to any open state in the transcript.
export function subscribeDisclosure(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// Grows by one on every change to any open state: a memo keyed by it re-reads the store.
export const disclosureRevision = (): number => revision;

/// The rows whose open state last changed, by `rowKey`, each with the revision it changed at. Bounded
/// (ROW_LIMIT): the oldest change is forgotten first.
const rowChanges = new Map<string, number>();
const ROW_LIMIT = 4000;

const rowKey = (sessionId: string | undefined, rowId: string) => `${sessionId ?? ""}\u0000${rowId}`;

/// The chat a disclosure session belongs to: a view's own toggles (`chat#thinking`) and the default
/// session are the chat's.
const chatOf = (sessionId: string | undefined): string => {
  if (!sessionId || sessionId === "__transcript__") return "";
  const view = sessionId.indexOf("#");
  return view < 0 ? sessionId : sessionId.slice(0, view);
};

/// The revision row `rowId` of chat `sessionId` last changed its open state at, or 0 when it never did
/// (as far as the bound reaches). A height drawn or estimated at another revision was taken in another
/// open state. O(1).
export function rowRevision(sessionId: string | undefined, rowId: string): number {
  if (rowChanges.size === 0) return 0;
  // A change kept in no chat (a thought's, thoughtChoices.ts) counts for the row in every chat.
  const chat = chatOf(sessionId);
  const globalRev = rowChanges.get(rowKey("", rowId)) ?? 0;
  if (chat === "") return globalRev;
  const chatRev = rowChanges.get(rowKey(chat, rowId)) ?? 0;
  return chatRev > globalRev ? chatRev : globalRev;
}

function recordRowChange(chat: string, id: string): void {
  const key = rowKey(chat, id);
  rowChanges.delete(key);
  rowChanges.set(key, revision);
}

function trimRowChanges(): void {
  while (rowChanges.size > ROW_LIMIT) rowChanges.delete(rowChanges.keys().next().value!);
}

function emitDisclosure(): void {
  // A snapshot: a listener that subscribes while this runs waits for the next change.
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) {
    const snap: (() => void)[] = [];
    for (const listener of listeners) snap.push(listener);
    listenersSnapshot = snap;
  }
  const snap = listenersSnapshot;
  for (let i = 0; i < snap.length; i += 1) snap[i]!();
}

function notifySingleRow(sessionId: string | undefined, row: string): void {
  revision += 1;
  recordRowChange(chatOf(sessionId), row);
  trimRowChanges();
  emitDisclosure();
}

/// Tells every listener the open state changed; `rows` (of chat `sessionId`) are the rows it changed.
export function notifyDisclosure(sessionId?: string, rows?: Iterable<string>): void {
  revision += 1;
  if (rows) {
    const chat = chatOf(sessionId);
    for (const id of rows) recordRowChange(chat, id);
    trimRowChanges();
  }
  emitDisclosure();
}

/// A page-lifetime space of the store: open choices by key, kept while the page lives (a row scrolled
/// out of the virtualized transcript and back keeps them). Map-like, so the old stores' callers keep
/// their calls; every write notifies the store's listeners once.
export class PageSpace {
  private readonly values = new Map<string, boolean>();
  /// `rowOf`: the row a key shows in, credited when a write names none.
  constructor(
    readonly name: string,
    private readonly rowOf?: (key: string) => string | undefined,
  ) {}
  private notifyFor(key: string, sessionId: string | undefined, rows: Iterable<string> | undefined): void {
    if (rows) {
      notifyDisclosure(sessionId, rows);
      return;
    }
    const row = this.rowOf?.(key);
    if (row !== undefined) notifySingleRow(sessionId, row);
    else notifyDisclosure(sessionId);
  }
  get size(): number {
    return this.values.size;
  }
  get(key: string): boolean | undefined {
    return this.values.get(key);
  }
  has(key: string): boolean {
    return this.values.has(key);
  }
  /// Sets `key`; `rows` are the rows of chat `sessionId` the change shows in.
  set(key: string, open: boolean, sessionId?: string, rows?: Iterable<string>): this {
    if (this.values.get(key) === open) return this;
    this.values.set(key, open);
    this.notifyFor(key, sessionId, rows);
    return this;
  }
  delete(key: string, sessionId?: string, rows?: Iterable<string>): boolean {
    if (!this.values.delete(key)) return false;
    this.notifyFor(key, sessionId, rows);
    return true;
  }
  /// Deletes every key `match` names, with one notification.
  deleteWhere(match: (key: string, open: boolean) => boolean): void {
    let changed = false;
    let touched: string[] | undefined;
    for (const [key, open] of this.values)
      if (match(key, open)) {
        this.values.delete(key);
        const row = this.rowOf?.(key);
        if (row !== undefined) {
          if (!touched) touched = [];
          touched.push(row);
        }
        changed = true;
      }
    if (changed) notifyDisclosure(undefined, touched);
  }
  clear(): void {
    if (this.values.size === 0) return;
    this.values.clear();
    notifyDisclosure();
  }
  entries(): IterableIterator<[string, boolean]> {
    return this.values.entries();
  }
  keys(): IterableIterator<string> {
    return this.values.keys();
  }
  [Symbol.iterator](): IterableIterator<[string, boolean]> {
    return this.values.entries();
  }
}

export const MAX_PAGE_SPACES = 64;
/// The page-lifetime spaces, by name.
const spaces = new Map<string, PageSpace>();

/// The page space `name` (created on first use).
export function pageSpace(name: string, rowOf?: (key: string) => string | undefined): PageSpace {
  const existing = spaces.get(name);
  if (existing) {
    spaces.delete(name);
    spaces.set(name, existing);
    return existing;
  }
  if (spaces.size >= MAX_PAGE_SPACES) {
    const oldest = spaces.keys().next().value;
    if (oldest !== undefined) spaces.delete(oldest);
  }
  const space = new PageSpace(name, rowOf);
  spaces.set(name, space);
  return space;
}

export function pageSpacesCountForTest(): number {
  return spaces.size;
}

export function withIsolatedPageSpacesForTest<T>(run: () => T): T {
  const saved = Array.from(spaces.entries());
  spaces.clear();
  try {
    return run();
  } finally {
    spaces.clear();
    for (const [key, value] of saved) spaces.set(key, value);
  }
}

/** Test/gallery reset of every page space and the row record. */
export function resetPageSpaces(): void {
  for (const space of spaces.values()) space.clear();
  rowChanges.clear();
  notifyDisclosure();
}
