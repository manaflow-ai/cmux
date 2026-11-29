// l10n-allow-file: test fixture text, not shipped UI.
// acpmux's surge digest ("Held during a message surge: …", hub/surge_triage.rs, provenance kind
// `surge_digest`) is acpmux's own prompt, not the person's. Leo, 2026-11-29: "this becomes literally
// empty worked for 0s because of the "held during a message surge" … if it's our own tooling we need
// to make it count as/look liek a tool call … so then instead of worked for 0s with this it just goes
// into the lower 17".
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { incomingPrompt } from "./incomingMessage";
import { WORKED, turnView } from "./turns";

const SURGE =
  "Held during a message surge: 3 message(s) in 2 thread(s) need you. Routine and handled ones stay in your inbox archive.\n- 2 from ci-watch";

const calls = (id: string, at: number, n: number): AcpmuxRow =>
  ({
    id,
    version: 1,
    at,
    kind: "activity",
    toolCount: n,
    items: Array.from({ length: n }, (_, i) => ({
      kind: "tool" as const,
      text: "ls",
      tool: { id: `${id}-${i}`, title: "ls", kind: "execute", status: "completed", command: "ls" },
    })),
  }) as AcpmuxRow;

const summary = (id: string, at: number, durationMs: number, toolCount: number): AcpmuxRow =>
  ({ id, version: 1, at, kind: "turnSummary", status: "completed", durationMs, toolCount }) as AcpmuxRow;

function surgeRow(id: string, at: number): AcpmuxRow {
  const meta = { _meta: { provenance: { kind: "surge_digest", digestId: "d1", promptIds: ["p1", "p2"] } } };
  return { id, version: 1, at, kind: "user", text: SURGE, incoming: incomingPrompt(SURGE, meta) } as AcpmuxRow;
}

function chat(): AcpmuxRow[] {
  return [
    { id: "ask", version: 1, at: 1_000, kind: "user", text: "Watch the build" } as AcpmuxRow,
    calls("look", 1_500, 1),
    { id: "reply", version: 1, at: 2_000, kind: "assistant", text: "Watching it." } as AcpmuxRow,
    summary("sum-0", 2_100, 1_100, 1),
    surgeRow("surge", 10_000),
    summary("sum-surge", 10_200, 200, 0),
    surgeRow("surge-2", 20_000),
    calls("work", 20_500, 17),
    summary("sum-work", 80_000, 60_000, 17),
  ];
}

test("the surge digest is acpmux's line, never the person's bubble", () => {
  const meta = { _meta: { provenance: { kind: "surge_digest" } } };
  expect(incomingPrompt(SURGE, meta)).toEqual({
    kind: "message",
    message: { name: "acpmux", text: SURGE, raw: SURGE, tooling: true },
  });
});

for (const family of ["claude", "codex"]) {
  test(`${family}: a surge digest's empty turn draws no "Worked for 0s" of its own`, () => {
    const shown = turnView(chat(), new Set(), { now: 200_000, working: false, agentFamily: family });
    console.log(
      JSON.stringify(shown.map((r) => [r.kind, r.id, r.durationMs, r.toolCount, r.workedRun?.length ?? r.workedRun])),
    );
    // No person's bubble carries the digest.
    expect(shown.some((r) => r.kind === "user" && !r.incoming && r.text === SURGE)).toBe(false);
    // One "Worked for" after the reply: the digest's turns join the 17 calls' line.
    const after = shown.slice(shown.findIndex((r) => r.id === "reply") + 1).filter((r) => r.kind === WORKED);
    expect(after).toHaveLength(1);
    expect(after.some((r) => r.durationMs === 200)).toBe(false);
    // That line holds both digests and the 17 calls, over both turns' time.
    expect(after[0]!.workedRun?.ids).toEqual(["worked-surge", "worked-surge-2"]);
    expect(after[0]!.durationMs).toBe(60_200);
  });
}
