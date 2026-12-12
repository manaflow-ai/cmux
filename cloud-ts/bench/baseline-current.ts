// Measure the current Cloud's start path with the same marks, through the signed-in cmux app:
//   bun bench/baseline-current.ts --target vm:vm_… -n 5             # warm: an existing running machine
//   bun bench/baseline-current.ts --target vm:vm_… -n 5 --resume    # the same machine, paused before each run
//   bun bench/baseline-current.ts --name cmux-test-ts-… -n 1        # new machine (killed afterwards)
//   … --cmux "/Applications/<app>.app/Contents/Resources/bin/cmux"  # the CLI of one installed app (default: cmux on PATH)
// Writes bench/results/current-<path>.json. Needs the cmux app running and signed in.
// A run counts only when the reply holds --expect (default 42, the answer to the default prompt).

import { parseArgs } from "node:util";

const { values: a } = parseArgs({
  options: {
    target: { type: "string" },
    name: { type: "string" },
    n: { type: "string", short: "n", default: "3" },
    model: { type: "string", default: "claude-haiku-5-5" },
    out: { type: "string" },
    cmux: { type: "string", default: "cmux" },
    resume: { type: "boolean", default: false },
    prompt: { type: "string", default: "What is 17 + 25? Answer with the number only." },
    expect: { type: "string", default: "42" },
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
const cmux = (args: string[]) => Bun.spawnSync([a.cmux!, ...args], { env: { ...process.env, BUN_OPTIONS: "" } });
const machine = a.target?.replace(/^vm:/, "");

const runs: Record<string, number>[] = [];
const failures: string[] = [];
for (let i = 0; i < Number(a.n); i++) {
  if (a.resume && machine) {
    const p = cmux(["vm", "pause", machine, "--json"]);
    if (p.exitCode !== 0) failures.push(`pause before run ${i}: ${p.stdout.toString().slice(0, 200)}`);
    // Until the machine reads as paused, then a moment more: a start right after a pause is not a resume.
    for (let k = 0; k < 60; k++) {
      if (/"status":"paused"/.test(cmux(["vm", "status", machine, "--json"]).stdout.toString())) break;
      await Bun.sleep(1000);
    }
    await Bun.sleep(3000);
  }
  const args = ["cloud", "start-chat", "--agent", "claude", "--model", a.model!, "--prompt", a.prompt!];
  if (a.target) args.push("--target", a.target, "--chat-name", `cmux-test-ts-${Date.now()}`, "--force");
  else if (a.name) args.push("--name", a.name, "--size", "sm");
  args.push("--wait", "--timeout", "600", "--no-focus", "--json");
  const p = cmux(args);
  const out = JSON.parse(p.stdout.toString() || "{}") as { stages?: Record<string, number>; message?: string; reply?: string };
  if (!out.stages || !String(out.reply ?? "").includes(a.expect!)) {
    failures.push(`run ${i}: ${out.message ?? (out.stages ? `wrong reply ${JSON.stringify(String(out.reply).slice(0, 80))}` : p.stderr.toString().slice(-300))}`);
    console.error(failures.at(-1));
    continue;
  }
  const row: Record<string, number> = {};
  for (const [k, v] of Object.entries(out.stages)) row[MAP[k] ?? k] = v;
  runs.push(row);
  console.log(JSON.stringify(row));
}
const path = a.resume ? "resume" : a.target ? "warm" : "new";
await Bun.write(a.out ?? `bench/results/current-${path}.json`, JSON.stringify({ path, model: a.model, at: new Date().toISOString(), runs, failures }, null, 2));
if (a.name) cmux(["cloud", "kill-machine", "--target", `machine:${a.name}`, "--confirm", "--json"]);
