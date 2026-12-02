// Measure the current Cloud's start path with the same marks, through the signed-in cmux app:
//   bun bench/baseline-current.ts --target vm:vm_… -n 3        # warm: an existing running machine
//   bun bench/baseline-current.ts --name cmux-test-ts-… -n 1   # new machine (killed afterwards)
// Writes bench/results/current-<path>.json. Needs the cmux app running and signed in.

import { parseArgs } from "node:util";

const { values: a } = parseArgs({
  options: {
    target: { type: "string" },
    name: { type: "string" },
    n: { type: "string", short: "n", default: "3" },
    model: { type: "string", default: "claude-haiku-5-5" },
    out: { type: "string" },
  },
});

// current mark -> cloud-ts mark
const MAP: Record<string, string> = {
  connect: "machine_ready",
  session_ready: "session_ready",
  sent: "prompt_sent",
  first_text: "first_text",
  reply: "turn_end",
};

const runs: Record<string, number>[] = [];
for (let i = 0; i < Number(a.n); i++) {
  const args = ["cloud", "start-chat", "--agent", "claude", "--model", a.model!, "--prompt", "Reply with exactly: ok"];
  if (a.target) args.push("--target", a.target, "--chat-name", `cmux-test-ts-${Date.now()}`, "--force");
  else if (a.name) args.push("--name", a.name, "--size", "sm");
  args.push("--wait", "--timeout", "600", "--no-focus", "--json");
  const p = Bun.spawnSync(["cmux", ...args]);
  const out = JSON.parse(p.stdout.toString() || "{}") as { stages?: Record<string, number>; message?: string };
  if (!out.stages) {
    console.error(`run ${i}: ${out.message ?? p.stderr.toString()}`);
    continue;
  }
  const row: Record<string, number> = {};
  for (const [k, v] of Object.entries(out.stages)) row[MAP[k] ?? k] = v;
  runs.push(row);
  console.log(JSON.stringify(row));
}
const path = a.target ? "warm" : "new";
await Bun.write(a.out ?? `bench/results/current-${path}.json`, JSON.stringify({ path, at: new Date().toISOString(), runs }, null, 2));
if (a.name) Bun.spawnSync(["cmux", "cloud", "kill-machine", "--target", `machine:${a.name}`, "--confirm", "--json"]);
