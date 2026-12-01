import { test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { runSimulation } from "../src/agent-session/acpmux/sim/run";
import { parseRecords } from "../src/agent-session/acpmux/sim/sanitize";
import { replayScenario } from "../src/agent-session/acpmux/sim/script";
test("dbg", () => {
  const records = parseRecords(readFileSync(join(import.meta.dir, "fixtures", "chat-sim", "leo-2205-subagent-burst.ndjson"), "utf8"));
  const r = runSimulation(replayScenario("b", records), { rowsInTraceUpTo: Infinity } as never);
  const bad = r.traces.findIndex((s) => (s.violations ?? []).some((v: any) => String(v.rule ?? v).startsWith("b-")));
  console.log("BAD", bad, JSON.stringify((r.traces[bad] as any)?.violations));
  for (let i = Math.max(0, bad - 4); i <= bad + 1 && i < r.traces.length; i++) {
    const s = r.traces[i]!;
    const rows = (s.rows ?? []).filter((x: any) => x.turn === 2);
    console.log(s.step, s.label, "|", rows.map((x: any) => `${x.id}:${x.kind}${x.live ? "*" : ""}${x.incoming ? "<" + x.incoming : ""}${x.fold ? " " + x.fold : ""}`).join(" | "));
  }
});
