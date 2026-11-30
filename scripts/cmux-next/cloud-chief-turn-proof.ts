#!/usr/bin/env bun
/**
 * One Chief turn on a cmux Cloud machine of staging, read back (Cloud Chiefs, workstream 12).
 *
 *   bun scripts/cmux-next/cloud-chief-turn-proof.ts --bundle chief.tgz --out DIR
 *
 * What OPTCHAT_CHIEF_TURN_CREDENTIALS=1 (optchat-chief src/turn_credential.rs) is for: a Chief host whose own environment
 * has a Claude credential, on a machine whose shared model route RESOLVES. acpmux fills the route from
 * /etc/cmux/model-plane.env into every agent it starts, for each name the agent lacks (cloud_model_plane.rs `missing`,
 * login_env.rs `apply_tokio_for`), so an inherited CLAUDE_CODE_OAUTH_TOKEN still gets ANTHROPIC_BASE_URL (the edge) and
 * the placeholder ANTHROPIC_API_KEY, which Claude Code uses before the token: the turn goes to the edge and fails when the
 * edge does not serve the machine. With the opt-in the host sends its credential as `_meta.acpmux.credentials`, and
 * acpmux unsets the route for that agent (agent_credentials.rs `apply`, agent/command.rs route unset). Where the route
 * does NOT resolve (staging and production today, cmux-platform#1839), acpmux drops it (`machine_plane`) and an
 * inherited credential reaches Claude with or without the opt-in (run 45566468249: both runs answered "OK").
 * tests/turn_model_route.rs pins which sessions get the credential.
 *
 * Staging has no resolving route, so this script makes one on its own test machine: it maps the hosts the image's
 * /etc/cmux/model-plane.env names to 127.0.0.1 in that machine's /etc/hosts (sudo -n), so the route resolves and
 * refuses, as an edge that does not serve the machine does.
 *
 * It signs in as the staging agent test account (CMUX_DOGFOOD_STACK_EMAIL and _PASSWORD), creates a machine named
 * `cmux-test-chief-<tag>`, copies the bundle (an optchat-chief built from this checkout and its measure/ driver) to it
 * through fs/write, and runs measure/chief_driver.py there twice, one turn each ("Reply with exactly one word: OK").
 * Both runs use the machine's own cmux-tui and an acpmux daemon of the machine's acpmux binary that the host starts (the
 * machine's running daemon is not dumpable, so optchat-chief's peer check, acpmux_peer.rs, refuses a host that did not
 * start it: run 45011412959), and both hosts have the Claude credential in their environment (a 0600 file the driver
 * deletes). The machine has no Claude sign-in.
 *
 * No real model (Leo, 2026-11-30: "id rather we just remove all the true calls to models cuz we've basically got a
 * handle on what kinds of tools and folders they expect at this point"). The credential is made up (a `claude
 * setup-token` shape, sk-ant-oat01-...), and the endpoint a credentialed turn reaches, api.anthropic.com, is the shared
 * model stub (tests/fixtures/model-stub) on the machine's loopback, scripted to answer "OK". The stub stands in for
 * Anthropic's default endpoint only: a `claude` wrapper first on the driver's PATH (its --bins) sets
 * ANTHROPIC_BASE_URL to the stub when Claude's environment has none, which is the opted-in agent's (acpmux unsets the
 * route for it), and leaves a set one alone, which is the control's (the refusing route). settings.json would not do:
 * its env outranks the process's, so the control's turn would reach the stub too. The stub logs each request's
 * credential SHA-256: the proof's turns must carry the made-up login (the credential hop), and the control's turn must
 * never reach the stub (it went to the route).
 *   control: without the opt-in; expected: no model reply (the turn goes to the refusing route).
 *   proof:   with OPTCHAT_CHIEF_TURN_CREDENTIALS=1; expected: a model reply.
 * Then it deletes the machine (also on a signal), and machines of an earlier run of this script over an hour old,
 * by their exact name. proof.json and summary.md go to --out. Secrets are scrubbed from every line printed.
 */
import { createHash, randomBytes } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { Api, Journey, MODEL_STUB_PY, STACK, directExec, judgeStubCredentials, listAllMachines, passwordSignIn, resolveBackend, scrub } from "./cloud-journey.ts";

const argValue = (flag: string, argv: string[]) => { const i = argv.indexOf(flag); return i >= 0 ? argv[i + 1] : undefined; };
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const shq = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;
/** Under FILE_MAX_BYTES (cmux-platform MachineGuest.ts, 8 MiB) once base64 is decoded. */
const PIECE = 6 * 1024 * 1024;
const NAME_PREFIX = "cmux-test-chief-";
const HOME = "/home/cmux";
/** How long a machine create keeps resending a timed-out request under its key. */
const CREATE_BUDGET_MS = 240_000;
const DIR = `${HOME}/.cmux-chief-proof`;
/** The machine's cmux-tui, as the journey finds it. */
const FIND_CMUX = 'c=$(command -v cmux-tui || true); [ -x "$HOME/.cmux/bin/cmux-tui" ] && c="$HOME/.cmux/bin/cmux-tui"; ';
export const NOT_SIGNED_IN = /not signed in|not logged in/i;
/** The model's own answer to "Reply with exactly one word: OK" (run 45014138990's "Can't answer “Reply with exactly one
 * word: OK” yet" quoted the prompt and must not pass). */
export const MODEL_OK = /^\W*ok\W*$/i;

/**
 * A fault of staging or of the shared Claude credential, not of the code under test (2026-11-25, asks-to-done-r1: the
 * check was red on PRs that only re-pinned this workflow's actions). Runs 45605939804 (exec 503 vm_unavailable),
 * 45650025721 (ECONNRESET after both turns ran), 45635285575 and 45592279564 (the shared token's weekly limit) judged
 * nothing about optchat-chief. Such a run ends NOT JUDGED with a warning, exit 0, and says which fault it was.
 */
/** The turn, the driver around it and the exec around that, each inside the next and all under staging's exec cap. */
const TURN_S = 150, DRIVER_S = 190, EXEC_MS = 210_000;
export const INFRA_FAULT = /\bvm_unavailable\b|\bvm_not_running\b|HTTP 50[234]\b|\b50[234] [a-z_]+|ECONNRESET|socket connection was closed|operation timed out|TimeoutError|fetch failed|still (?:creating|starting|provisioning|pending) after/i;
/** The model never ran: the credential's own limit, not the route the proof is about. */
export const CREDENTIAL_LIMIT = /hit your (?:weekly|daily|usage|session) limit|usage limit reached|rate[ _-]limit(?:ed)?|\boverloaded(?:_error)?\b|credit balance is too low/i;

/** Why a run could not judge the code, or null when it judged it. */
export function infraFault(error: string | null, proofReplies: string[] = []): string | null {
  if (error && INFRA_FAULT.test(error)) return `staging: ${error.replace(/\s+/g, " ").slice(0, 200)}`;
  const limit = proofReplies.find((x) => CREDENTIAL_LIMIT.test(x));
  if (limit) return `the shared Claude credential: ${limit.replace(/\s+/g, " ").slice(0, 200)}`;
  return null;
}

export type RunResult = { label: string; exit: string; replies: string[]; timeout: boolean | null; why: string; cut?: string | null };

/**
 * Why a finished pair judged nothing, or null when it judged the code: the proof's reply names the credential's
 * limit, or staging cut the proof's exec and the resend brought no reply (run 45659162179: both execs answered
 * 503 vm_unavailable at 237 s, the machine exec route's own cap, and the resend found nothing).
 */
export function notJudged(control: RunResult, proof: RunResult): string | null {
  if (judge("proof", proof) || !judge("control", control)) return null;
  return infraFault(null, proof.replies) ?? (proof.replies.length === 0 && proof.cut ? infraFault(proof.cut) : null);
}

/** A run's verdict: the proof wants a model reply ("OK"), the control none (its turn went to the refusing route). */
export function judge(label: "control" | "proof", r: RunResult): boolean {
  const text = r.replies.join("\n");
  if (label === "control") return !r.replies.some((x) => MODEL_OK.test(x.trim()));
  return r.replies.some((x) => MODEL_OK.test(x.trim())) && !NOT_SIGNED_IN.test(text);
}

/** The stub's turn: the one word the prompt asks for. */
export const STUB_SCRIPT = { version: 1, steps: [{ text: "OK" }] };
/** A made-up `claude setup-token` login (cloud-journey.ts validLogin's shape): no real credential exists. */
export const madeUpLogin = (seed = randomBytes(24).toString("hex")) => `sk-ant-oat01-chiefproofstub-${seed}`;

/**
 * The `claude` the driver's agents run: Anthropic's default endpoint is the stub. A start with a set
 * ANTHROPIC_BASE_URL (the control's route) keeps it. A start with none and a Claude credential (the opted-in agent's:
 * acpmux unset the route and sent the login) gets the stub's. A start with none and no credential would ask the real
 * api.anthropic.com with nothing, which fails as not signed in; it gets a closed loopback port, which fails the same way
 * without any real call. Each start appends its choice and the credential names it saw to `log`, never a value.
 */
export function claudeWrapper(real: string, port: number, log: string): string {
  return [
    "#!/bin/sh",
    `names=""; for n in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN; do eval "v=\\\${$n:-}"; [ -n "$v" ] && names="$names $n"; done`,
    `case " $* " in *" --settings"*) names="$names argv:--settings";; esac`,
    // Which run (the script writes its label beside the log before each) and who started this claude, for a start
    // that skipped the route: acpmux's agent or the Chief host's own.
    `names="$names run=$(cat ${shq(log)}.run 2>/dev/null) parent=$(tr '\\0' ' ' < /proc/$PPID/cmdline 2>/dev/null | cut -c1-80 | tr -s ' ' '_')"`,
    `if [ -n "\${ANTHROPIC_BASE_URL:-}" ]; then echo "start base_url=inherited creds=$names" >> ${shq(log)}; ` +
      `elif [ -n "\${CLAUDE_CODE_OAUTH_TOKEN:-}\${ANTHROPIC_API_KEY:-}\${ANTHROPIC_AUTH_TOKEN:-}" ]; then echo "start base_url=stub creds=$names" >> ${shq(log)}; export ANTHROPIC_BASE_URL=http://127.0.0.1:${port}; ` +
      `else echo "start base_url=closed creds=$names" >> ${shq(log)}; export ANTHROPIC_BASE_URL=http://127.0.0.1:9; fi`,
    `exec ${shq(real)} "$@"`,
    "",
  ].join("\n");
}

export type StubRow = { method?: string; step?: unknown; side?: boolean; tools?: string[]; cred_sha256?: string; protocol?: string };

/** The stub log's model requests (POSTs that took a step), one JSON line each. */
export function stubRows(log: string): StubRow[] {
  const rows: StubRow[] = [];
  for (const line of log.split("\n")) {
    try {
      const r = JSON.parse(line);
      if (r && typeof r === "object" && r.method === "POST" && "step" in r) rows.push(r);
    } catch { /* not a row */ }
  }
  return rows;
}

/**
 * The stub's verdict on the pair: the control's turn never reached the stub (it went to the route), and the proof's
 * turns did, each with the made-up login (judgeStubCredentials' launch-credential rule). Null when both hold.
 */
export function stubVerdict(control: StubRow[], proof: StubRow[], login: string): { error: string | null; detail: string } {
  const turn = (r: StubRow) => (r.tools ?? []).length > 0 && !r.side;
  const leaked = control.filter(turn).length;
  if (leaked) return { error: `the control's turn reached the stub (${leaked} model request(s)): the route did not hold it`, detail: "" };
  const want = createHash("sha256").update(login).digest("hex");
  const j = judgeStubCredentials(proof, want, true);
  if (j.error) return { error: `${j.error} (${proof.length} model request(s) from the proof)`, detail: "" };
  return { error: null, detail: `control: no model request reached the stub (${control.length} side); proof: ${j.detail}` };
}

export async function main(argv = process.argv.slice(2)): Promise<number> {
  const backend = resolveBackend(argValue("--backend", argv) ?? "staging");
  if (backend.name === "prod" || backend.stack === "prod") throw new Error("staging only");
  const bundle = argValue("--bundle", argv);
  if (!bundle) throw new Error("--bundle FILE (a .tgz with bin/optchat-chief and measure/)");
  const outDir = path.resolve(argValue("--out", argv) ?? "cloud-chief-turn-proof");
  mkdirSync(outDir, { recursive: true });
  const email = process.env.CMUX_DOGFOOD_STACK_EMAIL;
  const password = process.env.CMUX_DOGFOOD_STACK_PASSWORD;
  // A made-up Claude Code token (the model is the stub): the host takes the first of turn_credential.rs NAMES.
  const credName = "CLAUDE_CODE_OAUTH_TOKEN";
  const token = madeUpLogin();
  const nonce = `chiefproof-${randomBytes(6).toString("hex")}`;
  if (!email || !password) throw new Error("no agent test account: CMUX_DOGFOOD_STACK_EMAIL and CMUX_DOGFOOD_STACK_PASSWORD");
  // `<base36 start time>-<run>`: the sweep below reads the time back.
  const runId = (argValue("--run", argv) ?? "local").replace(/[^a-z0-9]/gi, "").toLowerCase();
  const tag = `${Date.now().toString(36)}-${runId}`;
  const J = new Journey(backend, outDir, { tag });
  J.secrets.push(password, token);
  const say = (line: string) => console.log(scrub(line, J.secrets));
  const report: Record<string, unknown> = { backend: backend.name, tag, credential: credName, runs: [] as RunResult[] };
  const api = new Api(backend.api);
  let machine: string | null = null;
  const remove = async (id: string) => {
    try { await api.deleteMachine(id, `${tag}-delete-${id}`); say(`deleted ${id}`); }
    catch (e) { say(`delete ${id}: ${(e as Error).message}`); }
  };
  const onSignal = async () => { if (machine) await remove(machine); process.exit(143); };
  process.on("SIGTERM", onSignal);
  process.on("SIGINT", onSignal);
  const write = (verdict: string) => {
    writeFileSync(path.join(outDir, "proof.json"), `${scrub(JSON.stringify({ ...report, verdict }, null, 2), J.secrets)}\n`);
    const rows = (report.runs as RunResult[]).map((r) => `| ${r.label} | ${r.exit} | ${r.timeout} | ${r.replies.map((x) => x.replace(/\s+/g, " ").slice(0, 300)).join(" / ") || "(none)"} | ${r.why.slice(0, 200)} |`);
    writeFileSync(path.join(outDir, "summary.md"), scrub(`## Chief turn on a Cloud machine (${backend.name})\n\nmachine \`${report.machine ?? "?"}\` (\`${NAME_PREFIX}${tag}\`), deleted: ${report.deleted ?? "?"}\n\n**${verdict}**\n\n| run | driver exit | timed out | Chief reply | note |\n|---|---|---|---|---|\n${rows.join("\n")}\n`, J.secrets));
  };
  let verdict = "FAIL: did not finish";
  try {
    api.bearer = await J.step("sign in (agent test account)", async () => {
      const s = await passwordSignIn(STACK[backend.stack], email, password);
      J.secrets.push(s.access, s.refresh);
      return { value: s.access, detail: "password" };
    });
    await J.step("user.ensure", async () => ({ value: await api.op("user.ensure", {}, `${tag}-ensure`), detail: "ok" }));
    // Earlier runs cut off before their delete: their exact name, over an hour old.
    const rows = await listAllMachines((p) => api.read("cloud.machine.list", p));
    for (const m of rows) {
      const t = new RegExp(`^${NAME_PREFIX}([0-9a-z]+)-[0-9a-z]+$`).exec(String(m?.name ?? ""));
      const at = t ? parseInt(t[1], 36) : NaN;
      if (Number.isFinite(at) && at > Date.UTC(2026, 0, 1) && Date.now() - at > 3_600_000 && m.status !== "deleted" && m.status !== "deleting") await remove(String(m.id));
    }
    machine = await J.step("create machine", async () => {
      // A create the API holds past op()'s 60 s request bound is sent again under the same key (it cannot make a
      // second machine), until CREATE_BUDGET_MS: runs 45563369047 and 45561125243 timed out at 60 s on staging.
      const t0 = Date.now();
      let a: any;
      for (let tries = 1; ; tries++) {
        try {
          a = await api.op("cloud.machine.create", { name: `${NAME_PREFIX}${tag}`, size: { cpu: 4, memory_mb: 8192, disk_mb: 16384 } }, `${tag}-create`);
          if (tries > 1) say(`create answered on try ${tries} after ${Math.round((Date.now() - t0) / 1000)} s`);
          break;
        } catch (e) {
          const timedOut = (e as Error)?.name === "TimeoutError" || /operation timed out/i.test(String((e as Error)?.message));
          if (!timedOut || Date.now() - t0 > CREATE_BUDGET_MS) throw new Error(`${(e as Error).message} (try ${tries}, ${Math.round((Date.now() - t0) / 1000)} s)`);
          say(`create try ${tries} timed out at ${Math.round((Date.now() - t0) / 1000)} s; sending it again under the same key`);
        }
      }
      const id = typeof a?.machine === "string" ? a.machine : a?.machine?.id ?? a?.machine_id ?? a?.id;
      if (typeof id !== "string") throw new Error(`create answered no machine id`);
      return { value: id, detail: id };
    });
    report.machine = machine;
    await J.step("machine running", async () => {
      const t0 = Date.now();
      for (;;) {
        const m = await api.read("cloud.machine.get", { machine }).catch(() => null);
        if (m?.status === "running" && m?.host) return { value: null, detail: `${Math.round((Date.now() - t0) / 1000)} s` };
        if (m?.status === "failed") throw new Error("machine failed");
        if (Date.now() - t0 > 300_000) throw new Error(`still ${m?.status} after 300 s`);
        await sleep(2000);
      }
    });
    const exec = directExec(api, machine, J);
    const run = async (command: string, timeoutMs = 120_000) => {
      const r = await exec(`export HOME=${HOME}; cd "$HOME"; ${command}`, timeoutMs);
      return { ...r, stdout: scrub(r.stdout, J.secrets), stderr: scrub(r.stderr, J.secrets) };
    };
    const writeFile = async (file: string, data: Buffer, mode: number) => {
      const w = await api.raw("POST", `/v1/cloud/machines/${machine}/fs/write`, { path: file, dataBase64: data.toString("base64"), mode }, 120_000);
      if (w.status < 200 || w.status >= 300 || w.body?.ok === false) throw new Error(`fs/write ${file}: HTTP ${w.status} ${String(w.body?.error?.code ?? "")}`);
    };
    await J.step("copy optchat-chief and its driver", async () => {
      const data = readFileSync(bundle);
      const n = Math.ceil(data.length / PIECE);
      await run(`rm -rf ${DIR} && mkdir -p ${DIR}/parts`);
      for (let i = 0; i < n; i++) await writeFile(`${DIR}/parts/${String(i).padStart(3, "0")}`, data.subarray(i * PIECE, (i + 1) * PIECE), 0o644);
      const r = await run(`cd ${DIR} && cat parts/* | tar xz && rm -rf parts && ./bin/optchat-chief --version 2>&1 | head -1`);
      if (r.code !== 0) throw new Error(`unpack: exit ${r.code} ${r.stderr.slice(-400)}`);
      return { value: null, detail: `${data.length} bytes in ${n} pieces; ${r.stdout.trim().slice(0, 120)}` };
    });
    const facts = await J.step("machine facts", async () => {
      const r = await run(`${FIND_CMUX}echo "cmux-tui=$c"; "$c" --version 2>&1 | head -1; ` +
        `for s in "$ACPMUX_SOCKET" "$HOME/.cmux/acpmux/acpmux.sock" "$HOME/.acpmux/acpmux.sock"; do [ -n "$s" ] && [ -S "$s" ] && { echo "acpmux_socket=$s"; break; }; done; ` +
        `echo "acpmux=$(command -v acpmux || true)"; echo "claude=$(command -v claude || ls $HOME/.local/bin/claude 2>/dev/null || true)"; ` +
        `ls $HOME/.claude/.credentials.json 2>/dev/null && echo has_claude_login || echo no_claude_login; ` +
        `getent hosts coderouter.cmux.internal >/dev/null && echo coderouter_resolves || echo coderouter_unresolved; uname -m; ldd --version 2>&1 | head -1; echo "cmux_bin=$(ls $HOME/.cmux/bin 2>/dev/null | tr '\\n' ' ')"`);
      const kv = Object.fromEntries(r.stdout.split("\n").filter((l) => l.includes("=")).map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1)]));
      if (!kv["cmux-tui"]) throw new Error(`no cmux-tui on the machine: ${r.stdout.slice(0, 400)}`);
      if (!kv.acpmux_socket) throw new Error(`no acpmux socket on the machine: ${r.stdout.slice(0, 400)}`);
      report.facts = r.stdout.trim();
      return { value: kv, detail: r.stdout.trim().replace(/\n/g, "; ").slice(0, 600) };
    });
    // The staging image has no Claude Code (run 45014138990: "acpmux has no harness named claude"). The image is
    // another lane's; this test machine only gets the official installer's copy in ~/.local/bin.
    if (!facts.claude) await J.step("install Claude Code on this test machine", async () => {
      const r = await run(`curl -fsSL https://claude.ai/install.sh | bash >/tmp/claude-install.log 2>&1; tail -3 /tmp/claude-install.log; "$HOME/.local/bin/claude" --version`, 280_000);
      if (r.code !== 0) throw new Error(`install: exit ${r.code} ${(r.stdout + r.stderr).slice(-400)}`);
      return { value: null, detail: r.stdout.trim().split("\n").pop() ?? "" };
    });
    // The state the opt-in is for: the machine's model route resolves (header). Every host the image's route names goes
    // to 127.0.0.1 in this test machine's /etc/hosts; nothing listens there on 443, so the route refuses.
    await J.step("make the machine's model route resolve (and refuse)", async () => {
      const r = await run(`f=/etc/cmux/model-plane.env; [ -r "$f" ] || { echo "no $f"; exit 3; }; ` +
        `hosts=$(sed -n "s/^export \\(ANTHROPIC_BASE_URL\\|OPENAI_BASE_URL\\|CMUX_CODEROUTER_URL\\)='https:\\/\\/\\([^/:']*\\).*/\\2/p" "$f" | sort -u | tr '\\n' ' '); ` +
        `[ -n "$hosts" ] || { echo "no base URL host in $f"; exit 3; }; ` +
        `for h in $hosts; do getent hosts "$h" >/dev/null || echo "127.0.0.1 $h" | sudo -n tee -a /etc/hosts >/dev/null || exit 4; done; ` +
        `for h in $hosts; do getent hosts "$h" >/dev/null || { echo "$h still does not resolve"; exit 5; }; echo "resolves=$h"; done`);
      if (r.code !== 0) throw new Error(`route: exit ${r.code} ${(r.stdout + r.stderr).trim().slice(-400)}`);
      report.route = r.stdout.trim();
      return { value: null, detail: r.stdout.trim().replace(/\n/g, "; ") };
    });
    // The driver's bins: this checkout's optchat-chief, the machine's cmux-tui, and acpmux as the machine runs it.
    const acpmux = facts.acpmux ? `ln -sf ${shq(facts.acpmux)} ${DIR}/bin/acpmux` : `printf '#!/bin/sh\\nexec %s acp "$@"\\n' ${shq(facts["cmux-tui"])} > ${DIR}/bin/acpmux && chmod +x ${DIR}/bin/acpmux`;
    await run(`ln -sf ${shq(facts["cmux-tui"])} ${DIR}/bin/cmux-tui && ${acpmux}`);
    // The model: the shared stub on the machine's loopback, and the `claude` wrapper that makes it Anthropic's default
    // endpoint (header). The wrapper is in the driver's --bins, first on its PATH, where acpmux finds `claude`.
    const stubDir = `${DIR}/stub`;
    const stubLog = `${stubDir}/stub.log`;
    const readStub = async () => stubRows((await run(`cat ${stubLog} 2>/dev/null; true`)).stdout);
    await J.step("model stub on the machine", async () => {
      await run(`mkdir -p ${stubDir}`);
      await writeFile(`${stubDir}/model_stub.py`, readFileSync(MODEL_STUB_PY), 0o644);
      await writeFile(`${stubDir}/script.json`, Buffer.from(JSON.stringify(STUB_SCRIPT)), 0o644);
      const r = await run(`cd ${stubDir} && rm -f stub.log ready && (nohup setsid python3 model_stub.py --port 0 --script script.json --nonce ${shq(nonce)} ` +
        `--log stub.log --ready-file ready > stub.out 2>&1 < /dev/null &); for i in $(seq 100); do [ -s ready ] && break; sleep 0.2; done; ` +
        `port=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' ready 2>/dev/null || true); ` +
        `[ -n "$port" ] && curl -fsS -m 3 "http://127.0.0.1:$port/__stub/info" | grep -q ${shq(nonce)} || { echo stub-down; tail -5 stub.out; exit 3; }; ` +
        `real=$(PATH="$HOME/.local/bin:$PATH" command -v claude) && real=$(readlink -f "$real") || { echo "no claude"; exit 4; }; ` +
        `echo "port=$port"; echo "real=$real"; ` +
        `echo "settings_base_url=$(grep -c ANTHROPIC_BASE_URL $HOME/.claude/settings.json 2>/dev/null || echo 0)"`);
      const kv = Object.fromEntries(r.stdout.split("\n").filter((l) => l.includes("=")).map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1).trim()]));
      if (r.code !== 0 || !kv.port || !kv.real) throw new Error(`stub: exit ${r.code} ${(r.stdout + r.stderr).trim().slice(-400)}`);
      // settings.json's env outranks the wrapper's: a base URL there sends both turns elsewhere.
      if (kv.settings_base_url !== "0") throw new Error(`~/.claude/settings.json sets ANTHROPIC_BASE_URL, which outranks the wrapper's stub`);
      // Written by the exec user (an fs/write file is not its own), so the agents can run it.
      const wrapper = Buffer.from(claudeWrapper(kv.real, Number(kv.port), `${stubDir}/claude-starts.log`)).toString("base64");
      const w = await run(`printf %s ${wrapper} | base64 -d > ${DIR}/bin/claude && chmod 0755 ${DIR}/bin/claude && PATH=${DIR}/bin:$PATH command -v claude`);
      if (w.stdout.trim() !== `${DIR}/bin/claude`) throw new Error(`the wrapper is not the driver's claude: ${w.stdout.trim()}`);
      report.stub = { port: Number(kv.port), claude: kv.real };
      return { value: null, detail: `stub on 127.0.0.1:${kv.port}; ${DIR}/bin/claude wraps ${kv.real}` };
    });
    const oneRun = async (label: "control" | "proof"): Promise<RunResult> => {
      // fs/write's file is not the exec user's (run 45010085517: a 0600 one was unreadable), so it is 0644 in a 0700
      // directory of the exec user's, as the journey's login copy (cloud-journey.ts); the driver deletes it.
      const login = `${DIR}/private/${label}.login.env`;
      await run(`mkdir -p ${DIR}/private && chmod 700 ${DIR}/private && echo ${label} > ${stubDir}/claude-starts.log.run`);
      // The driver's --login-env reads only a Claude Code token; the file is also sourced into the driver's environment
      // (the host inherits it), so an API key reaches the host without ever being on a command line.
      await writeFile(login, Buffer.from(`${credName}=${token}\n`), 0o644);
      const optIn = label === "proof" ? "--env OPTCHAT_CHIEF_TURN_CREDENTIALS=1" : "";
      const out = `${DIR}/${label}`;
      // In the foreground, inside one exec: a machine with no exec in flight stops on its own (run 45007797355
      // stopped 3 min into a background driver polled every 10 s: 409 vm_not_running; cloud-journey.ts 43983037186).
      let done = false;
      let cut: string | null = null;
      try {
        // One resend when staging refuses the exec (run 45605939804: 503 vm_unavailable on a running machine). The
        // driver deleted the login file, so it is written again first (run 45659162179's resend exited 1 at once).
        const driver = (cmd: string) => run(cmd, EXEC_MS).catch(async (e) => {
          if (!INFRA_FAULT.test(String((e as Error)?.message))) throw e;
          cut = (e as Error).message;
          say(`${label}: exec ${cut}; sending it once more in 15 s`);
          await sleep(15_000);
          await writeFile(login, Buffer.from(`${credName}=${token}\n`), 0o644);
          return run(cmd, EXEC_MS);
        });
        // The driver and its turn end inside the machine exec route's cap (237 s in run 45659162179), so staging
        // never cuts a turn that is still running.
        const d = await driver(`export PATH="$HOME/.local/bin:$PATH"; set -a; . ${login}; set +a; timeout -k 5 ${DRIVER_S} python3 ${DIR}/measure/chief_driver.py --scenario smoke --only s03 --out ${out} --bins ${DIR}/bin ` +
          `--login-env ${login} --delete-login-env --turn-timeout ${TURN_S} --max-settle 0 ${optIn} ` +
          `> ${DIR}/${label}.log 2>&1 < /dev/null; echo "driver_exit=$?"`);
        done = /driver_exit=0\b/.test(d.stdout);
        say(`${label}: ${d.stdout.trim().split("\n").pop()}`);
      } catch (e) {
        report[`${label}_exec_error`] = (e as Error).message;
        report[`${label}_machine_row`] = await api.read("cloud.machine.get", { machine }).then((m: any) => ({ status: m?.status, pause_reason: m?.pause_reason ?? m?.pauseReason, paused_by: m?.paused_by ?? m?.pausedBy }), () => "read failed");
        say(`${label}: exec ${(e as Error).message}; machine ${JSON.stringify(report[`${label}_machine_row`])}`);
        throw e;
      }
      const r = await run(`tail -c 3000 ${DIR}/${label}.log; echo; echo ==RAW==; cat ${out}/raw.json 2>/dev/null || echo '{}'; echo; echo ==CONV==; ` +
        `python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps([" ".join(p.get("text","") for p in m.get("parts",[]) if p.get("type")=="text")[:1500] for m in d.get("messages",[]) if m.get("author")=="agent_mux"]))' ${out}/conversation.json 2>/dev/null; ` +
        `echo ==HOST==; grep -iE "credential|not signed|not logged|turn.end|error|refused" ${out}/host.log 2>/dev/null | tail -20; echo ==TAIL==; tail -n 25 ${out}/host.log 2>/dev/null`);
      const raw = (() => { try { return JSON.parse(r.stdout.split("==RAW==")[1].split("==CONV==")[0]); } catch { return {}; } })();
      const res0 = raw?.results?.[0];
      let replies: string[] = (res0?.msgs ?? []).map((m: any) => String(m.text));
      if (!replies.length) { try { replies = JSON.parse(r.stdout.split("==CONV==")[1].split("==HOST==")[0].trim() || "[]"); } catch { /* none */ } }
      writeFileSync(path.join(outDir, `${label}.log`), r.stdout);
      await run(`rm -f ${login}`);
      return { label, exit: done ? "exit 0" : "nonzero or timed out", replies, timeout: res0?.timeout ?? null, why: r.stdout.split("==HOST==")[1]?.split("==TAIL==")[0]?.trim().slice(-600) ?? "", cut };
    };
    const control = await oneRun("control");
    (report.runs as RunResult[]).push(control);
    say(`control replies: ${JSON.stringify(control.replies)}`);
    const controlRows = await readStub();
    const proof = await oneRun("proof");
    (report.runs as RunResult[]).push(proof);
    say(`proof replies: ${JSON.stringify(proof.replies)}`);
    const proofRows = (await readStub()).slice(controlRows.length);
    const starts = (await run(`cat ${stubDir}/claude-starts.log 2>/dev/null; true`)).stdout.trim();
    const stub = stubVerdict(controlRows, proofRows, token);
    report.stub = { ...(report.stub as object), control_requests: controlRows.length, proof_requests: proofRows.length, claude_starts: starts.split("\n").filter(Boolean), verdict: stub.error ?? stub.detail };
    const cOk = judge("control", control);
    const pOk = judge("proof", proof);
    J.record({ step: "control: no opt-in, resolving route: no model reply", status: cOk ? "pass" : "fail", ms: 0, detail: JSON.stringify(control.replies).slice(0, 400) });
    J.record({ step: "proof: opted-in host gets a model reply", status: pOk ? "pass" : "fail", ms: 0, detail: JSON.stringify(proof.replies).slice(0, 400) });
    J.record({ step: "model stub: the proof's turns carried the credential, the control's never reached it", status: stub.error ? "fail" : "pass", ms: 0, detail: stub.error ?? stub.detail });
    const credential = notJudged(control, proof);
    if (credential) {
      verdict = `NOT JUDGED (infra): ${credential}`;
      return 0;
    }
    verdict = pOk && cOk && !stub.error
      ? `PASS: the opted-in Chief replied ${JSON.stringify(proof.replies.join(" ").slice(0, 200))} from the model stub (${stub.detail}); the control got no model reply`
      : !pOk ? `FAIL: no model reply from the opted-in Chief${stub.error ? ` (model stub: ${stub.error}; claude starts: ${starts.replace(/\n/g, ", ") || "none"})` : ""}`
      : !cOk ? "FAIL: the control got a model reply, so the route did not take over"
      : `FAIL: model stub: ${stub.error}`;
    return pOk && cOk && !stub.error ? 0 : 1;
  } catch (e) {
    const fault = infraFault(String((e as Error)?.message ?? e));
    if (!fault) throw e;
    verdict = `NOT JUDGED (infra): ${fault}`;
    return 0;
  } finally {
    if (machine) {
      await remove(machine);
      const m = await api.read("cloud.machine.get", { machine }).catch(() => null);
      report.deleted = !m || m.status === "deleted" || m.status === "deleting";
    }
    write(verdict);
    say(verdict);
    // A GitHub warning annotation, so a NOT JUDGED green is never read as a pass.
    if (verdict.startsWith("NOT JUDGED")) console.log(`::warning title=Chief turn proof not judged::${scrub(verdict, J.secrets).replace(/[\r\n%]/g, " ")}`);
  }
}

if (import.meta.main) main().then((c) => process.exit(c), (e) => { console.error(String((e as Error).message ?? e)); process.exit(1); });
