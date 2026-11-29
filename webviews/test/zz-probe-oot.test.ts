import { test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
const S = Date.UTC(2026, 10, 29, 2, 0, 0);
const r = (id: string, kind: string, s: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: S + s * 1000,
  ...extra,
});
const prompt = r("u-1", "user", 0, { text: "hi" });
const reply = r("a-1", "assistant", 2, { text: "done" });
const sum = r("s-1", "turnSummary", 3, { status: "completed", durationMs: 3000 });
const comp = r("compaction-9", "compaction", 50, { compaction: { state: "running" } });
for (const working of [false, true])
  for (const rows of [[prompt, reply, sum, comp], [comp]]) {
    test(`w=${working} n=${rows.length}`, () => {
      const out = turnView(rows, new Set(), { working, agentFamily: "claude", now: S + 60000 });
      console.log(working, rows.length, JSON.stringify(out.map((x) => [x.id, x.kind, x.liveState])));
    });
  }
