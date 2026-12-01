import { test } from "bun:test";
import { runSimulation } from "../src/agent-session/acpmux/sim/run";
import { SCENARIOS } from "../src/agent-session/acpmux/sim/scenarios";
test("dbg", () => {
  const r = runSimulation(SCENARIOS[process.env.SC!]!());
  for (const s of r.traces) {
    const rows = (s.rows ?? []).filter((x) => x.turn >= Number(process.env.TURN ?? 0));
    console.log(s.step, s.label, "|", rows.map((x) => `${x.id}:${x.kind}${x.live ? "*" : ""}${x.calls !== undefined ? "c" + x.calls : ""}${x.running ? "r" + x.running : ""} g${x.gap}${x.fold ? " " + x.fold : ""}`).join(" | "));
  }
});
