/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.

/**
 * Deterministic duress proof for the row-page publish ordering fixed by #79028.
 * The daemon answers a page while the document receives append batches. The fixed host exposes
 * pageBefore(), whose promise resolves after the page snapshot is published, so read-ahead can
 * queue the next page without racing the current commit.
 *
 * This bench applies a page into a StorePart, feeds 24 appends before committing that part, and
 * repeats the sequence for 300 rows. The A/B wrapper runs it once per side under CPU pressure.
 */
import { ChatRowsHost, type ChatRowsPost } from "../src/agent-session/acpmux/rows/host";
import { StorePart } from "../src/agent-session/acpmux/rows/store";
import { type ChatRow } from "../src/agent-session/acpmux/rows/wire";

const ROWS = Number(process.env.DURESS_ROWS ?? 300);
const APPENDS = Number(process.env.DURESS_APPENDS ?? 24);
const PAGE_SIZE = Number(process.env.DURESS_PAGE_SIZE ?? 24);
const SPIN_MS = Number(process.env.DURESS_SPIN_MS ?? 2);
if (
  ![ROWS, APPENDS, PAGE_SIZE, SPIN_MS].every(Number.isSafeInteger) ||
  ROWS < 2 ||
  APPENDS < 1 ||
  PAGE_SIZE < 1 ||
  SPIN_MS < 0
)
  throw new Error(
    "DURESS_ROWS, DURESS_APPENDS and DURESS_PAGE_SIZE must be positive integers; DURESS_SPIN_MS must be non-negative",
  );

type ReadAheadHost = ChatRowsHost & { pageBefore?: (sid: string) => Promise<void> };
const SID = "duress-row-store";

function row(id: number): ChatRow {
  return { id, rev: 1, kind: "text", turn: id, at: 1794480726 + id, open: false, body: { text: `row ${id}` }, est: 1 };
}

function spin(ms: number): void {
  const end = performance.now() + ms;
  while (performance.now() < end) Math.imul(17, 31);
}

function pageRows(from: number, to: number): ChatRow[] {
  return Array.from({ length: Math.max(0, to - from + 1) }, (_, index) => row(from + index));
}

function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

let pageReplies = 0;
let appendBatches = 0;
let published = 0;
const replyTimes: number[] = [];
let reply: (() => void) | undefined;
let host: ReadAheadHost;

const post: ChatRowsPost = async (method, params) => {
  if (method === "chat.rows.open") return { sid: params.sid };
  if (method !== "chat.rows.page") return {};
  const from = Number(params.before);
  check(Number.isSafeInteger(from), "page request did not name a before edge");
  queueMicrotask(() => {
    const started = performance.now();
    const pagePart = new StorePart();
    const first = Math.max(1, from - PAGE_SIZE);
    const page = { sid: SID, edition: 1, rows: pageRows(first, from - 1), hasBefore: first > 1, hasAfter: true };
    host.store.applyPart(pagePart, [{ kind: "chatPage", page }]);
    for (let batch = 0; batch < APPENDS; batch += 1) {
      spin(SPIN_MS);
      const appendPart = new StorePart();
      const id = ROWS + 1 + appendBatches * APPENDS + batch;
      host.store.applyPart(appendPart, [
        { kind: "chatOp", sid: SID, replay: false, op: { op: "row", seq: id, row: row(id) } },
      ]);
      host.store.commit(appendPart);
      appendBatches += 1;
    }
    host.store.commit(pagePart);
    pageReplies += 1;
    published += 1;
    replyTimes.push(performance.now() - started);
    reply?.();
  });
  return {};
};

host = new ChatRowsHost(post, undefined, () => SID) as ReadAheadHost;
await host.open(SID);
host.store.applyBatch([
  {
    kind: "chatWindow",
    replaces: true,
    window: {
      sid: SID,
      cursor: ROWS,
      edition: 1,
      rows: pageRows(ROWS - PAGE_SIZE + 1, ROWS),
      hasBefore: true,
      hasAfter: false,
    },
  },
]);

const pageBefore = (host as unknown as { pageBefore?: (sid: string) => Promise<void> }).pageBefore;
const started = performance.now();
if (pageBefore) {
  // The caller owns the loop. Each promise resolves after one page publishes, so the next call
  // observes the newly published edge and cannot race the prior StorePart commit.
  while (host.store.snapshot(SID)?.hasBefore) await pageBefore.call(host, SID);
} else {
  check(host.page(SID, "before"), "baseline did not issue its first page");
  check(!host.page(SID, "before"), "baseline accepted two concurrent pages");
  await new Promise<void>((resolve) => (reply = resolve));
}
const elapsedMs = performance.now() - started;
const snapshot = host.store.snapshot(SID);
check(snapshot, "row snapshot disappeared");
if (pageBefore) {
  check(!snapshot.hasBefore, `read-ahead stopped with ${snapshot.rows[0]?.id} as its first row`);
  check(pageReplies >= Math.ceil((ROWS - PAGE_SIZE) / PAGE_SIZE), "read-ahead did not publish every page");
}

console.log(
  JSON.stringify(
    {
      scope: "row-store page publication under concurrent appends",
      mode: pageBefore ? "after" : "before",
      rows: ROWS,
      pageSize: PAGE_SIZE,
      concurrentAppends: APPENDS,
      spinMsPerAppend: SPIN_MS,
      pageReplies,
      appendBatches,
      published,
      rowsAtEnd: snapshot.rows.length,
      elapsedMs: Number(elapsedMs.toFixed(3)),
      pageReplyP95Ms: Number(
        (replyTimes.length ? replyTimes.sort((a, b) => a - b)[Math.floor(replyTimes.length * 0.95)]! : 0).toFixed(3),
      ),
      readAhead: Boolean(pageBefore),
      pass: pageBefore ? !snapshot.hasBefore : pageReplies === 1,
    },
    null,
    2,
  ),
);
