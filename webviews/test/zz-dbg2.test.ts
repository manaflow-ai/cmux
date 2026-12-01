import { test } from "bun:test";
import { runSimulation } from "../src/agent-session/acpmux/sim/run";
import { SCENARIOS } from "../src/agent-session/acpmux/sim/scenarios";
test("dbg", () => {
  const r = runSimulation(SCENARIOS[process.env.SC ?? "overload-storm"]!());
  const from = Number(process.env.FROM ?? 0), to = Number(process.env.TO ?? 1e9);
  for (const s of r.traces) {
    if (s.step < from || s.step > to) continue;
    const tail = (s.rows ?? []).filter((x) => x.turn >= Number(process.env.TURN ?? 7)).map((x) => `${x.id}:${x.kind}${x.live ? "*" : ""}`);
    console.log(s.step, s.label, s.turn, "|", tail.join(" "), s.violations.map((v) => v.rule + " " + v.detail).join(";"));
  }
});
