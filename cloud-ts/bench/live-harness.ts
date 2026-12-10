// A live check of one real harness through the whole stack (client -> control plane -> machine
// -> the harness's ACP adapter -> its model). Not part of `bun test`: it needs the adapter
// installed and signed in on this computer, and it spends a few model calls.
//
//   bun bench/live-harness.ts claude --model haiku
//   bun bench/live-harness.ts codex --effort low
//   bun bench/live-harness.ts opencode
//
// It prints what the machine reports for the pickers, runs a turn with tool calls (answering
// permission cards), changes the mode mid-thread, kills the adapter process and checks that
// the next prompt loads the session, then steers a running turn. Each check prints ok / FAIL.
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AgentKind, ChatEvent, FromControl } from "@cloud-ts/protocol";
import { CloudClient } from "@cloud-ts/client";
import { start } from "../server/control/src/main.ts";

const args = process.argv.slice(2);
const agent = (args[0] ?? "claude") as AgentKind;
const flag = (k: string) => (args.includes(`--${k}`) ? args[args.indexOf(`--${k}`) + 1] : undefined);
const model = flag("model");
const effort = flag("effort");
const mode = flag("mode") ?? "default";
const turnMs = Number(flag("timeout") ?? 180_000);

const dir = mkdtempSync(join(tmpdir(), "cloud-ts-live-"));
const app = await start({ port: 0, dataDir: dir, pool: { sm: 1 }, warmAgents: `${agent}:1`, idlePauseMs: 0, development: false });
const client = new CloudClient({ baseUrl: app.url });
let failed = 0;
const check = (name: string, ok: unknown, detail = "") => {
  if (!ok) failed++;
  console.log(`${ok ? "  ok  " : " FAIL "} ${name}${detail ? `  (${detail})` : ""}`);
};
async function until<T>(what: string, f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = turnMs): Promise<T | undefined> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) {
      check(`${what} within ${ms} ms`, false);
      return undefined;
    }
    await Bun.sleep(20);
  }
}
const of = <K extends ChatEvent["t"]>(evs: ChatEvent[], t: K) => evs.filter((e): e is Extract<ChatEvent, { t: K }> => e.t === t);
const said = (evs: ChatEvent[]) =>
  of(evs, "text")
    .filter((e) => !e.parent)
    .map((e) => e.text)
    .join("");

try {
  // ---- pickers before any thread ----
  const info = await until("the machine reports the harness's options", async () => (await client.harnesses()).find((h) => h.id === agent && (h.options || h.error)), 90_000);
  console.log(`\n${agent}: ${info?.command}  version ${info?.version ?? "?"}  auth ${info?.auth ?? "?"}`);
  if (info?.error) console.log(`  start error: ${info.error}`);
  const o = info?.options;
  console.log(`  models  (${o?.models?.length ?? 0}): ${o?.models?.slice(0, 8).map((m) => m.id).join(", ")}${(o?.models?.length ?? 0) > 8 ? ", …" : ""}   current ${o?.model}`);
  console.log(`  efforts (${o?.efforts?.length ?? 0}): ${o?.efforts?.map((m) => m.id).join(", ")}   current ${o?.effort}`);
  console.log(`  modes   (${o?.modes?.length ?? 0}): ${o?.modes?.map((m) => m.id).join(", ")}   current ${o?.mode}  aliases ${JSON.stringify(o?.modeAliases)}`);
  console.log(`  other settings: ${o?.config?.filter((c) => !["model", "thought_level", "mode"].includes(c.category ?? "")).map((c) => `${c.id}=${c.current}`).join(", ")}`);
  console.log(`  commands: ${info?.commands?.length ?? 0}   caps ${JSON.stringify(info?.caps)}`);
  check("harness is installed and starts", info?.available && o);
  check("models listed", (o?.models?.length ?? 0) > 0);
  check("modes listed", (o?.modes?.length ?? 0) > 0);
  if (!o) throw new Error("harness did not start");

  // ---- a thread with its pickers, a turn with tools, permission cards answered ----
  const seen: ChatEvent[] = [];
  const live = client.live((m: FromControl) => {
    if (m.op === "snapshot") seen.push(...m.events.map((e) => e.ev));
    if (m.op !== "event") return;
    seen.push(m.e.ev);
    if (m.e.ev.t === "permission") {
      const allow = m.e.ev.options.find((x) => x.kind?.startsWith("allow")) ?? m.e.ev.options[0]!;
      live.send({ op: "permission", threadId: m.threadId, requestId: m.e.ev.id, optionId: allow.id });
    }
    if (m.e.ev.t === "question") live.send({ op: "answer", threadId: m.threadId, requestId: m.e.ev.id, action: "decline" });
  });
  const t = await client.createThread({
    agent,
    model,
    effort,
    mode,
    prompt: "Do these in order: run the shell command `echo hello-cloud`; create a file named note.txt containing the single word one; then reply with the single word done.",
  });
  live.send({ op: "sub", threadId: t.id });
  const turns = () => of(seen, "turn_end").length;
  const settled = (n: number) => until(`turn ${n} ends`, () => turns() >= n && app.control.getThread(t.id)!.status !== "working");
  await until("thread leaves starting", () => app.control.getThread(t.id)!.status !== "starting");
  await settled(1);
  let th = app.control.getThread(t.id)!;
  console.log(`\nturn 1: marks ${JSON.stringify(th.marks)}`);
  console.log(`  events: ${Object.entries(Object.groupBy(seen, (e) => e.t)).map(([k, v]) => `${k}×${v!.length}`).join(" ")}`);
  const tools = new Map(of(seen, "tool").map((e) => [e.id, e]));
  for (const tool of tools.values()) console.log(`  tool ${tool.kind ?? "?"} ${tool.name ?? ""} "${tool.title.slice(0, 60)}" ${tool.status} content=[${tool.content?.map((c) => c.type).join(",") ?? ""}] exit=${tool.exit?.code ?? "-"}`);
  for (const e of of(seen, "error")) console.log(`  error: ${e.message}`);
  console.log(`  text: ${JSON.stringify(said(seen).slice(0, 200))}`);
  console.log(`  usage: ${JSON.stringify(th.usage)}`);
  check("warm start (no harness spawn on the path)", th.marks.path === "pool" && (th.marks.session_ready ?? 1e9) - (th.marks.session_sent ?? 0) < 1500, `session_ready - session_sent = ${((th.marks.session_ready ?? 0) - (th.marks.session_sent ?? 0)).toFixed(1)} ms`);
  check("thread options show what was asked", (!model || th.options?.model === o.models?.find((m) => m.id === model || model.includes(m.id))?.id) && (!effort || th.options?.effort === effort), `model ${th.options?.model} effort ${th.options?.effort} mode ${th.options?.mode}`);
  check("turn ended normally", of(seen, "turn_end")[0]?.stop === "end_turn", of(seen, "turn_end")[0]?.stop);
  check("assistant text streamed", /done/i.test(said(seen)));
  check("a command ran with its output", [...tools.values()].some((x) => x.kind === "execute" && x.status === "done") && (of(seen, "tool_output").some((e) => e.data.includes("hello-cloud")) || JSON.stringify([...tools.values()]).includes("hello-cloud")));
  // Adapters differ here: Claude and Codex send a diff, OpenCode sends the edit as text (its input and output are kept).
  check("a file edit arrived", [...tools.values()].some((x) => x.kind === "edit" && x.status === "done"), [...tools.values()].some((x) => x.content?.some((c) => c.type === "diff")) ? "with a diff" : "no diff from this adapter");
  check("usage / context numbers", th.usage && (th.usage.used !== undefined || th.usage.turn !== undefined));
  check("slash commands listed", (of(seen, "commands").at(-1)?.commands.length ?? 0) > 0);

  // ---- change the mode mid-thread ----
  const planAlias = o.modeAliases?.plan;
  if (planAlias) {
    await client.configure(t.id, { mode: "plan" });
    check("mode changed to plan mid-thread", await until("pickers show plan", () => app.control.getThread(t.id)!.options?.permissionMode === "plan", 20_000));
    await client.configure(t.id, { mode });
    check(`mode changed back to ${mode}`, await until("pickers show the mode again", () => app.control.getThread(t.id)!.options?.permissionMode === mode, 20_000));
  } else console.log("  (no plan mode on this harness)");
  const otherModel = o.models?.find((m) => m.id !== th.options?.model);
  if (otherModel && flag("switch-model")) {
    await client.configure(t.id, { model: otherModel.id });
    check(`model changed to ${otherModel.id} mid-thread`, await until("pickers show the model", () => app.control.getThread(t.id)!.options?.model === otherModel.id, 20_000));
  }

  // ---- the adapter process dies; the next prompt loads the session ----
  const before = app.control.getThread(t.id)!.options;
  const machinePid = (app.driver as unknown as { procs: Map<string, { pid: number }> }).procs.get(app.control.providerId(th.machineId!)!)!.pid;
  const kids = (await new Response(Bun.spawn(["pgrep", "-P", String(machinePid)], { stdout: "pipe" }).stdout).text()).split("\n").filter(Boolean);
  for (const pid of kids) process.kill(Number(pid), "SIGKILL");
  console.log(`\nkilled ${kids.length} adapter process(es) of the machine`);
  await Bun.sleep(300);
  await client.prompt(t.id, "Which single word did you write into note.txt earlier? Reply with just that word.");
  await settled(2);
  const after = seen.slice(seen.findIndex((e) => e.t === "resumed"));
  console.log(`  resumed: ${JSON.stringify(of(seen, "resumed"))}`);
  console.log(`  text: ${JSON.stringify(said(after).slice(0, 200))}`);
  check("the session came back (resume or load)", of(seen, "resumed").some((e) => e.how !== "new"));
  check("the agent kept its context", /\bone\b/i.test(said(after)));
  th = app.control.getThread(t.id)!;
  check("the thread's settings were applied again", th.options?.model === before?.model && th.options?.effort === before?.effort && th.options?.mode === before?.mode, `model ${th.options?.model} effort ${th.options?.effort} mode ${th.options?.mode}; before the kill: model ${before?.model} effort ${before?.effort} mode ${before?.mode}`);

  // ---- queue and steer ----
  const base = turns();
  const mark = seen.length;
  await client.prompt(t.id, "Count from 1 to 40, one number per line, with a one-sentence remark after each number.");
  await until("the counting turn streams", () => said(seen.slice(mark)).length > 10, 60_000);
  await client.prompt(t.id, "Reply with exactly: queued-ok");
  const q = await until("the second prompt is queued", () => of(seen.slice(mark), "queue").at(-1)?.items[0], 10_000);
  check("a prompt during a turn is queued", q?.text === "Reply with exactly: queued-ok");
  await client.prompt(t.id, "Stop counting now. Reply with exactly: steered-ok", { steer: true });
  await until("the steered and queued turns end", () => /queued-ok/.test(said(seen.slice(mark))) && app.control.getThread(t.id)!.status === "idle");
  console.log(`  turn ends: ${of(seen, "turn_end").slice(base).map((e) => e.stop).join(", ")}   steer support: ${info?.caps?.steer ? "in-turn" : "interrupt"}`);
  check("the steer reached the agent", /steered-ok/.test(said(seen.slice(mark))));
  check("the queued prompt ran after", /queued-ok/.test(said(seen.slice(mark))));
  live.close();
} catch (e) {
  check(`run: ${(e as Error).message}`, false);
} finally {
  app.stop();
}
console.log(failed ? `\n${failed} check(s) failed` : "\nall checks passed");
process.exit(failed ? 1 : 0);
