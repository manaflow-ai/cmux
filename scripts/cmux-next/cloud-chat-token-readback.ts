/**
 * Live readback of `cmux chat --on cloud --cloud-token-file PATH` and `--on auto` (cmux#68725) from a host with no
 * signed-in cmux app: this CI runner. Signs in as the staging agent test account (CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD),
 * writes its access token to a 0600 file in a 0700 folder, and runs CMUX_PATH `chat --on cloud|auto
 * --cloud-token-file FILE --prompt ... --wait --json` CHAT_TOKEN_READBACK_RUNS times each (default 3). The token is
 * never in argv, never in the child's CMUX_CLOUD_ACCESS_TOKEN (the flag is what is tested) and is scrubbed from
 * everything printed. Per probe: started (exit 0 with a session), seconds to the reply, the placement and Auto's
 * stderr reason. A report, not a gate: it exits 0 unless it could not run at all.
 *
 * Every machine a probe made is deleted at the end, pass or fail: the answer's machine_id, plus any machine the
 * account's list gained during the probe that no other job names (not `cloud journey ...` or `cmux-test-...`).
 */
import { spawnSync } from "node:child_process";
import { appendFileSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Api, listAllMachines, passwordSignIn, resolveBackend, scrub, STACK } from "./cloud-journey.ts";

const env = process.env;
const die = (why: string): never => {
  console.error(`chat token readback: FAIL: ${why}`);
  process.exit(1);
};
const cmux = env.CMUX_PATH || die("CMUX_PATH (the cmux-tui to test) is not set");
const email = env.CMUX_DOGFOOD_STACK_EMAIL;
const password = env.CMUX_DOGFOOD_STACK_PASSWORD;
if (!email || !password) die("no CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD (the agent test account)");
const runs = Math.max(1, Math.min(5, Number(env.CHAT_TOKEN_READBACK_RUNS) || 3));
const backend = resolveBackend(env.TARGET || "staging");
const { access } = await passwordSignIn(STACK[backend.stack], email!, password!);
const secrets = [password!, access];
const api = new Api(backend.api);
api.bearer = access;

const dir = mkdtempSync(join(env.RUNNER_TEMP || tmpdir(), "chat-token-"));
const tokenFile = join(dir, "team-token");
writeFileSync(tokenFile, `${access}\n`, { mode: 0o600 });

const idOf = (r: any): string => String(r?.id ?? r?.machine_id ?? "");
const listIds = async (): Promise<Map<string, any>> => {
  const rows = await listAllMachines((params) => api.read("cloud.machine.list", params), 20, { partial: true }).catch(() => [] as any[]);
  return new Map(rows.filter((r) => r?.status !== "deleted" && r?.status !== "deleting").map((r) => [idOf(r), r]));
};
const othersName = (name: unknown) => typeof name === "string" && (name.startsWith("cloud journey") || name.startsWith("cmux-test-"));
const made = new Set<string>();

type Row = { on: string; n: number; started: boolean; exit: number | null; reply_s: number | null; wall_s: number; placement: string; auto_why: string; reply: string; error: string };
const rows: Row[] = [];

function find(v: any, keys: string[]): any {
  if (!v || typeof v !== "object") return undefined;
  for (const k of keys) if (v[k] !== undefined && v[k] !== null) return v[k];
  for (const x of Object.values(v)) {
    const got = find(x, keys);
    if (got !== undefined) return got;
  }
  return undefined;
}

async function probe(on: string, n: number): Promise<void> {
  const before = await listIds();
  const t0 = Date.now();
  const childEnv: Record<string, string | undefined> = { ...env, CMUX_CLOUD_API_URL: backend.api, CMUX_DOGFOOD_STACK_PASSWORD: "", CMUX_DOGFOOD_STACK_EMAIL: "" };
  delete childEnv.CMUX_CLOUD_ACCESS_TOKEN;
  delete childEnv.CMUX_TOKEN;
  const r = spawnSync(cmux, ["chat", "--on", on, "--cloud-token-file", tokenFile, "--prompt", "Reply with the single word OK.", "--wait", "--timeout", "5m", "--json"], {
    env: childEnv,
    encoding: "utf8",
    timeout: 420_000,
  });
  const wall = (Date.now() - t0) / 1000;
  const out = scrub(r.stdout ?? "", secrets);
  const err = scrub(r.stderr ?? "", secrets);
  let answer: any;
  for (const line of out.trim().split("\n").reverse()) {
    try {
      answer = JSON.parse(line);
      break;
    } catch {}
  }
  if (!answer) try { answer = JSON.parse(out); } catch {}
  const why = err.split("\n").map((l) => { try { return JSON.parse(l)?.progress; } catch { return undefined; } }).find((p) => typeof p === "string" && p.startsWith("auto:")) ?? "";
  const machine = find(answer, ["machine_id"]);
  if (typeof machine === "string" && machine) made.add(machine);
  const after = await listIds();
  for (const [id, row] of after) if (id && !before.has(id) && !othersName(row?.name ?? row?.title)) made.add(id);
  const session = find(answer, ["session_id"]);
  const reply = find(answer, ["reply"]);
  const placement = find(answer, ["placement"]) ?? (machine ? `cloud ${machine}` : find(answer, ["target", "on"]) ?? "");
  const replyMs = find(answer, ["reply_ms", "first_reply_ms", "turn_ms"]);
  const row: Row = {
    on, n,
    started: r.status === 0 && typeof session === "string",
    exit: r.status,
    reply_s: typeof replyMs === "number" ? replyMs / 1000 : (r.status === 0 && reply !== undefined ? wall : null),
    wall_s: wall,
    placement: typeof placement === "string" ? placement : JSON.stringify(placement),
    auto_why: why,
    reply: typeof reply === "string" ? reply.slice(0, 120) : JSON.stringify(reply ?? null).slice(0, 120),
    error: r.status === 0 ? "" : (find(answer, ["code"]) ? `${find(answer, ["code"])}: ${find(answer, ["message"]) ?? ""}` : (err || out).slice(-600)),
  };
  rows.push(row);
  console.log(`probe ${on} #${n}: ${JSON.stringify(row)}`);
  console.log(`  stderr: ${err.slice(-1500)}`);
  console.log(`  stdout: ${out.slice(-1500)}`);
}

try {
  for (const on of ["cloud", "auto"]) for (let n = 1; n <= runs; n++) await probe(on, n);
} finally {
  rmSync(dir, { recursive: true, force: true });
  for (const id of made) {
    await api.deleteMachine(id, `chat-token-readback-${env.GITHUB_RUN_ID || Date.now()}-delete-${id}`).then(
      () => console.log(`deleted ${id}`),
      (e: Error) => console.error(`${id} NOT deleted: ${scrub(e.message, secrets)}`),
    );
  }
}

const table = [
  "| on | # | started | exit | reply s | wall s | placement | Auto's reason | reply / error |",
  "|---|---|---|---|---|---|---|---|---|",
  ...rows.map((r) => `| ${r.on} | ${r.n} | ${r.started} | ${r.exit} | ${r.reply_s?.toFixed(1) ?? "-"} | ${r.wall_s.toFixed(1)} | ${r.placement.replace(/\|/g, "/")} | ${r.auto_why.replace(/\|/g, "/")} | ${(r.started ? r.reply : r.error).replace(/[|\n]/g, " ").slice(0, 200)} |`),
  "",
  `machines deleted: ${[...made].join(", ") || "none"}`,
].join("\n");
console.log(table);
if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `\n### cmux chat --cloud-token-file readback (${backend.name})\n\n${table}\n`);
