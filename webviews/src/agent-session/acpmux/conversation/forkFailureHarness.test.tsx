// l10n-allow-file: test fixture error text, not shipped UI.
// Historical failed turns copied across a cross-harness fork (or sitting before a mid-chat
// failover) must name the harness that actually ran them, never the chat's new harness.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { turnView, turnViewFrom } from "./turns";
import { TurnActionsContext, type TurnActions } from "./turnActions";
import { TurnFooter } from "./TurnRows";

const SESSION = "fork-antigravity";
const RATE_LIMIT = "API Error: 529 overloaded_error";
const SIGNED_OUT = "Not logged in · Please run /login";

function replay(events: EventRecord[]): AcpmuxSnapshot {
  let snapshot: AcpmuxSnapshot | undefined;
  const client = AcpmuxDirectClient.replay(SESSION, events, (next) => (snapshot = next));
  try {
    client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return snapshot!;
}

function renderFooter(row: AcpmuxRow, actions: TurnActions): string {
  return renderToStaticMarkup(
    <TurnActionsContext.Provider value={actions}>
      <TurnFooter row={row} />
    </TurnActionsContext.Provider>,
  );
}

const antigravityActions = (extra: Partial<TurnActions> = {}): TurnActions => ({
  route: { harness: "antigravity", name: "Antigravity" },
  switchModel: () => {},
  ...extra,
});

const codexActions = (extra: Partial<TurnActions> = {}): TurnActions => ({
  route: { harness: "codex", name: "Codex" },
  switchModel: () => {},
  ...extra,
});

test("copied Claude capacity failures before a fork onto Antigravity name Claude Code, not Antigravity", () => {
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p1", turnId: "t1", text: "fix workspace flash" },
    },
    // Legacy/older-daemon turn_result: no `harness` field on the record itself.
    {
      seq: 2,
      at: 2_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t1", promptId: "p1", status: "failed", errorText: RATE_LIMIT },
    },
    {
      seq: 3,
      at: 3_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p1~resume-1", turnId: "t2", text: "continue" },
    },
    {
      seq: 4,
      at: 4_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t2", promptId: "p1~resume-1", status: "failed", errorText: "API Error: 429 rate_limit_error" },
    },
    {
      seq: 5,
      at: 5_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "forked",
      msg: {
        parentId: "parent-claude",
        forkSeq: 4,
        from: "transcript",
        harness: "antigravity",
        fromHarness: "claude",
      },
    },
    {
      seq: 6,
      at: 6_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p3", turnId: "t3", text: "continue" },
    },
    {
      seq: 7,
      at: 7_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t3", promptId: "p3", status: "failed", errorText: "503 Service Unavailable" },
    },
  ];

  const snapshot = replay(events);
  const shaped = turnView(snapshot.rows, new Set(), { now: 10_000 });
  const failed = shaped.filter((row) => row.kind === "turnSummary" && row.status === "failed");
  expect(failed).toHaveLength(3);

  const firstCard = renderFooter(failed[0]!, antigravityActions());
  const secondCard = renderFooter(failed[1]!, antigravityActions());
  const thirdCard = renderFooter(failed[2]!, antigravityActions());

  expect(firstCard).toContain("Claude Code is rate limited or out of capacity.");
  expect(firstCard).not.toContain("Antigravity");
  expect(secondCard).toContain("Claude Code is rate limited or out of capacity.");
  expect(secondCard).not.toContain("Antigravity");
  expect(thirdCard).toContain("Antigravity is rate limited or out of capacity.");
});

test("a turn_result carrying its own harness survives a chained fork onto a third harness", () => {
  // Claude -> Codex -> Antigravity: intermediate forked notice is not in HISTORY_KINDS,
  // so only the stamped harness on turn_result identifies the original Claude turn.
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p1", turnId: "t1", text: "first turn" },
    },
    {
      seq: 2,
      at: 2_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t1", promptId: "p1", status: "failed", errorText: RATE_LIMIT, harness: "claude" },
    },
    {
      seq: 3,
      at: 3_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "forked",
      msg: {
        parentId: "parent-codex",
        forkSeq: 2,
        from: "transcript",
        harness: "antigravity",
        fromHarness: "codex",
      },
    },
  ];

  const snapshot = replay(events);
  const shaped = turnView(snapshot.rows, new Set(), { now: 10_000 });
  const failed = shaped.find((row) => row.kind === "turnSummary" && row.status === "failed");
  expect(failed).toBeDefined();

  const card = renderFooter(failed!, antigravityActions());
  expect(card).toContain("Claude Code is rate limited or out of capacity.");
  expect(card).not.toContain("Codex");
  expect(card).not.toContain("Antigravity");
});

test("a failure before a mid-chat failover keeps its original harness name and proxy", () => {
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p1", turnId: "t1", text: "check build" },
    },
    {
      seq: 2,
      at: 2_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t1", promptId: "p1", status: "failed", errorText: "Unable to connect (ECONNREFUSED)" },
    },
    {
      seq: 3,
      at: 3_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "failover",
      msg: { from: "claude-sr", to: "codex" },
    },
    {
      seq: 4,
      at: 4_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p2", turnId: "t2", text: "try again" },
    },
    {
      seq: 5,
      at: 5_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t2", promptId: "p2", status: "failed", errorText: "429 Too Many Requests" },
    },
  ];

  const snapshot = replay(events);
  const shaped = turnView(snapshot.rows, new Set(), { now: 10_000 });
  const failed = shaped.filter((row) => row.kind === "turnSummary" && row.status === "failed");
  expect(failed).toHaveLength(2);

  const beforeCard = renderFooter(failed[0]!, codexActions());
  const afterCard = renderFooter(failed[1]!, codexActions());

  expect(beforeCard).toContain("Claude Code could not reach subrouter.");
  expect(beforeCard).not.toContain("Codex");
  expect(afterCard).toContain("Codex is rate limited or out of capacity.");
});

test("a historical sign-in failure from another harness does not offer the current harness's login", () => {
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p1", turnId: "t1", text: "run tests" },
    },
    {
      seq: 2,
      at: 2_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: { turnId: "t1", promptId: "p1", status: "failed", errorText: SIGNED_OUT },
    },
    {
      seq: 3,
      at: 3_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "forked",
      msg: { parentId: "parent-claude", forkSeq: 2, from: "transcript", harness: "antigravity", fromHarness: "claude" },
    },
  ];

  const snapshot = replay(events);
  const shaped = turnView(snapshot.rows, new Set(), { now: 10_000 });
  const failed = shaped.find((row) => row.kind === "turnSummary" && row.status === "failed");
  expect(failed).toBeDefined();

  const card = renderFooter(failed!, antigravityActions({ reauthenticate: () => {} }));
  expect(card).toContain("Claude Code is signed out");
  expect(card).not.toContain("Antigravity");
  expect(card).not.toContain("Sign in again");
});

test("incremental reuse updates an earlier failure's version and harness when a failover arrives later", () => {
  const user1: AcpmuxRow = { id: "user-1", version: 1, at: 1_000, kind: "user", text: "start", turnId: "t1" };
  const fail1: AcpmuxRow = {
    id: "summary-t1",
    version: 1,
    at: 2_000,
    kind: "turnSummary",
    status: "failed",
    error: RATE_LIMIT,
    turnId: "t1",
  };
  const failover: AcpmuxRow = {
    id: "failover-3",
    version: 1,
    at: 3_000,
    kind: "failover",
    failover: { from: "claude", to: "codex" },
  };
  const expanded = new Set<string>();
  const first = turnViewFrom([user1, fail1], expanded, { now: 10_000 });
  const beforeRow = first.rows.find((row) => row.kind === "turnSummary")!;

  const second = turnViewFrom([user1, fail1, failover], expanded, { now: 10_000 }, first);
  const afterRow = second.rows.find((row) => row.kind === "turnSummary")!;

  expect(afterRow.version).not.toBe(beforeRow.version);
  const card = renderFooter(afterRow, codexActions());
  expect(card).toContain("Claude Code is rate limited or out of capacity.");
  expect(card).not.toContain("Codex");
});

test("loading an older failed turn before an already-rendered fork divider still attributes it to the parent harness", () => {
  const forked: AcpmuxRow = {
    id: "forked-from-4",
    version: 1,
    at: 4_000,
    kind: "notice",
    text: "Forked from another chat. Everything above is from that chat.",
    forkFromHarness: "claude",
  };
  const nextUser: AcpmuxRow = { id: "user-5", version: 1, at: 5_000, kind: "user", text: "continue", turnId: "t2" };
  const expanded = new Set<string>();
  const initial = turnViewFrom([forked, nextUser], expanded, { now: 10_000 });

  const oldUser: AcpmuxRow = { id: "user-1", version: 1, at: 1_000, kind: "user", text: "fix flash", turnId: "t1" };
  const oldFail: AcpmuxRow = {
    id: "summary-t1",
    version: 1,
    at: 2_000,
    kind: "turnSummary",
    status: "failed",
    error: RATE_LIMIT,
    turnId: "t1",
  };
  const paged = turnViewFrom([oldUser, oldFail, forked, nextUser], expanded, { now: 10_000 }, initial);
  const failedRow = paged.rows.find((row) => row.kind === "turnSummary")!;
  const card = renderFooter(failedRow, antigravityActions());
  expect(card).toContain("Claude Code is rate limited or out of capacity.");
  expect(card).not.toContain("Antigravity");
});
