// First-run receipts for the AutoCloud first-run case table (hq docs/findings/2026-11-29-autocloud-first-run-cases.md).
// `cloud-journey.ts --first-run` runs these on the person's agent VM after its first exec, and reads back what the
// person would see:
// - each provider's own sign-in, from the unmodified CLI on the VM (the sign-in URL's host and path, never its query
//   or code, and never finished: a finished sign-in needs a person's own provider account);
// - which login the agent VM holds (`acpmux machine-auth --json`: names and verdicts, never a token);
// - whether a fork of the agent VM (a sub-agent's work VM) holds a provider login (G3: it must not).
// Pure helpers live here so the parsing and verdicts are tested without a VM (cloud-journey-first-run.test.ts).

export const FIRST_RUN_FLOW_STEP = "first-run: provider sign-in flows (row 5)";
export const FIRST_RUN_AUTH_STEP = "first-run: which login where (agent VM)";
export const FIRST_RUN_FORK_STEP = "first-run: fork holds no login (G3)";

/** One provider's unmodified sign-in command, run on the VM with no input and cut off at `seconds`. */
export const FLOW_AGENTS = [
  { agent: "claude", bin: "claude", args: "auth login --claudeai" },
  { agent: "codex", bin: "codex", args: "login --device-auth" },
] as const;

const MARK = "@@first-run";

/** The guest command for every flow plus acpmux's own view of each agent's sign-in (`harness login ID --status`). */
/** The places a machine's agent CLIs live: the login profile's PATH (an exec shell is not a login shell), the person's
 *  own installs, and the image's launchers in /etc/cmux (web/services/vms/images/devbox/agent-auth.sh). */
export const AGENT_PATH = 'for f in /etc/profile.d/*.sh; do [ -r "$f" ] && . "$f" >/dev/null 2>&1; done; export PATH="$HOME/.cmux/bin:$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.bun/bin:/usr/local/bin:$PATH:/etc/cmux"; ';

export function flowCommand(seconds = 20): string {
  const flows = FLOW_AGENTS.map(({ agent, bin, args }) =>
    `echo "${MARK} flow ${agent}"; b=$(command -v ${bin} 2>/dev/null); if [ -n "$b" ]; then echo "via $b"; d=$(mktemp -d); (cd "$d" && timeout ${seconds} "$b" ${args} </dev/null 2>&1 | head -c 6000); echo; echo "${MARK} exit ${agent} $?"; rm -rf "$d"; else echo "${MARK} missing ${agent}"; fi`);
  const status = ["claude", "codex", "gemini"].map((agent) =>
    `echo "${MARK} status ${agent}"; acpmux harness login ${agent} --status --json 2>&1 | head -c 2000; echo`);
  return [AGENT_PATH, ...flows, ...status, `echo "${MARK} list gemini"; acpmux harness login gemini --list --json 2>&1 | head -c 2000; echo`, `echo "${MARK} end"`].join("; ").replace("; ; ", "; ");
}

/** Split the guest's output into the sections `flowCommand` marked. */
export function sections(stdout: string): Map<string, string> {
  const out = new Map<string, string>();
  let key: string | null = null;
  for (const line of stdout.split("\n")) {
    const m = new RegExp(`^${MARK} (flow|status|list|missing) (\\w+)`).exec(line);
    if (m) {
      key = m[1] === "missing" ? `flow ${m[2]}` : `${m[1]} ${m[2]}`;
      if (m[1] === "missing") out.set(key, "(not installed)");
      else out.set(key, "");
      continue;
    }
    if (line.startsWith(`${MARK} `)) { key = null; continue; }
    if (key) out.set(key, `${out.get(key)}${line}\n`);
  }
  return out;
}

/** Every https URL in `text`, as host and path only: a sign-in URL's query holds its state and code. */
export function urlHosts(text: string): string[] {
  const seen = new Set<string>();
  // A CLI colours its link: an ANSI escape after the URL is not part of it (run 3 read "codex/device%1B[0m").
  for (const m of text.replace(/\x1b\[[0-9;]*[A-Za-z]/g, " ").matchAll(/https:\/\/[^\s"'<>)\]]+/g)) {
    try {
      const u = new URL(m[0]);
      seen.add(`${u.host}${u.pathname.replace(/\/+$/, "")}`);
    } catch { /* not a URL */ }
  }
  return [...seen];
}

/** Whether the output shows a one-time device code (the code itself is never kept). */
export const showsDeviceCode = (text: string): boolean => /\b[A-Z0-9]{4,5}-[A-Z0-9]{4,5}\b/.test(text);

/** The hosts each provider's own sign-in must use: a sign-in through any other host is one we intermediate. */
export const PROVIDER_HOSTS: Record<string, RegExp> = {
  claude: /(^|\.)(claude\.ai|claude\.com|anthropic\.com)$/,
  codex: /(^|\.)(openai\.com|chatgpt\.com)$/,
};

export type FlowReceipt = { agent: string; installed: boolean; urls: string[]; own_host: boolean; device_code: boolean; status: string };

export function flowReceipts(stdout: string): FlowReceipt[] {
  const s = sections(stdout);
  return FLOW_AGENTS.map(({ agent }) => {
    const text = s.get(`flow ${agent}`) ?? "";
    const urls = urlHosts(text);
    return {
      agent,
      installed: text !== "(not installed)" && s.has(`flow ${agent}`),
      urls,
      own_host: urls.length > 0 && urls.every((u) => PROVIDER_HOSTS[agent].test(u.split("/")[0])),
      device_code: showsDeviceCode(text),
      status: statusWord(s.get(`status ${agent}`) ?? ""),
    };
  });
}

/** acpmux's sign-in status for an agent, as one word or code (never its JSON, which can name a file). */
export function statusWord(text: string): string {
  try {
    const j = JSON.parse(text.trim());
    const v = j?.status ?? j?.state ?? j?.signed_in ?? j?.error?.code ?? j?.code;
    if (v !== undefined) return String(v);
    return Object.keys(j ?? {}).slice(0, 6).join(",") || "empty";
  } catch {
    return text.trim().split("\n").pop()?.slice(0, 120) || "none";
  }
}

/** Gemini's sign-in ways as acpmux lists them (G6: API key only). */
export function geminiWays(stdout: string): string {
  const text = sections(stdout).get("list gemini") ?? "";
  try {
    const j = JSON.parse(text.trim());
    const ways = j?.ways ?? j?.methods ?? j?.value ?? j;
    return JSON.stringify(ways).slice(0, 300);
  } catch {
    return text.trim().slice(0, 300) || "none";
  }
}

export function flowDetail(stdout: string): string {
  const rows = flowReceipts(stdout).map((r) => !r.installed
    ? `${r.agent}: CLI not on the VM`
    : `${r.agent}: ${r.urls.length ? r.urls.join(" ") : "no URL"} (${r.own_host ? "the provider's own host" : "NOT only the provider's host"}${r.device_code ? ", a device code shown" : ""}); acpmux status ${r.status}`);
  return `${rows.join("; ")}; gemini ways ${geminiWays(stdout)}`;
}

/** The flow step fails when an installed CLI's sign-in names a host that is not its provider's. */
export function flowProblem(stdout: string): string | null {
  const bad = flowReceipts(stdout).filter((r) => r.installed && r.urls.length > 0 && !r.own_host);
  return bad.length ? `sign-in through a host that is not the provider's: ${bad.map((r) => `${r.agent} ${r.urls.join(" ")}`).join("; ")}` : null;
}

/** The machine-auth command, tolerant of the flag's place. */
/** Once: it exits non-zero when the machine is not ok (entry.rs machine_auth_not_ok), which is a reading, not a failure. */
export const MACHINE_AUTH = `${AGENT_PATH}acpmux --json machine-auth 2>/dev/null; echo; echo "${MARK} exit machine-auth $?"`;

/** One job on a fork, the way a sub-agent's work VM gets one (`acpmux sub-fork-job`, sub_fork_run.rs job_main): a
 *  `Job` (sub_fork_wire.rs) on stdin whose command is `true`, in a throwaway git checkout, its frames on stdout. A
 *  fork's job scrubs harness logins before it runs (cmux#68382), so the fork's machine-auth is read again after it. */
export const FORK_JOB = `d=$(mktemp -d) && git -C "$d" init -q && git -C "$d" -c user.name=j -c user.email=j@example.invalid commit -q --allow-empty -m j && ` +
  `printf '{"checkout":"%s","prompt":"","name":"cmux-journey-fork-job","command":"true","cwd":"%s"}' "$d" "$d" | ` +
  `(${AGENT_PATH}acpmux sub-fork-job) 2>&1 | head -c 4000; echo; echo "${MARK} exit sub-fork-job $?"; rm -rf "$d"`;

/** What the fork's job answered, as frames (`{"done":{"exit":N,…}}`, `{"error":"…"}`). A failed login scrub
 *  (`workload.login_scrub_failed`) or no frame at all is a problem; any other frame is recorded. */
export function forkJobReading(stdout: string): { problem: string | null; detail: string } {
  const body = stdout.split(`${MARK} exit`)[0];
  const frames: string[] = [];
  for (const line of body.split("\n")) {
    try {
      const f = JSON.parse(line.trim());
      if (f?.done) frames.push(`done exit ${f.done.exit}`);
      else if (typeof f?.error === "string") frames.push(`error ${f.error.slice(0, 200)}`);
      else if (f && typeof f === "object" && !Array.isArray(f)) frames.push(Object.keys(f)[0] ?? "?");
    } catch { /* not a frame */ }
  }
  const scrub = frames.find((f) => f.includes("login_scrub_failed"));
  if (scrub) return { problem: `the fork's job answered: ${scrub}`, detail: frames.join(", ") };
  if (!frames.length) return { problem: `the fork's job answered no frame: ${body.trim().slice(0, 200) || "(nothing)"}`, detail: "" };
  return { problem: null, detail: frames.join(", ") };
}

export type AuthReading = { holds: string[]; login_files: string[]; credential_env: string[]; raw_keys: string[] };

/** Names only from `machine-auth --json`: which agents hold a credential, the login file names and env names. */
export function authReading(stdout: string): AuthReading {
  const body = stdout.split(`${MARK} exit`)[0];
  const start = body.indexOf("{");
  let j: any = {};
  try { j = JSON.parse(body.slice(start, body.lastIndexOf("}") + 1)); } catch { throw new Error(`machine-auth printed no JSON: ${body.trim().slice(0, 200) || "(nothing)"}`); }
  const v = j?.value ?? j;
  const agents: any[] = Array.isArray(v?.agents) ? v.agents : Array.isArray(v) ? v : Object.entries(v?.agents ?? {}).map(([k, a]: [string, any]) => ({ agent: k, ...a }));
  const names = (x: unknown): string[] => Array.isArray(x) ? x.map((e: any) => typeof e === "string" ? e : String(e?.name ?? e?.path ?? e?.file ?? "")).filter(Boolean) : [];
  const holds: string[] = [], files: string[] = [], env: string[] = [];
  for (const a of agents) {
    const id = String(a?.agent ?? a?.id ?? a?.harness ?? "?");
    if (a?.holds_credential === true) holds.push(id);
    for (const f of names(a?.login_files)) files.push(`${id}:${f.split("/").pop()}`);
    for (const e of names(a?.credential_env)) env.push(`${id}:${e}`);
  }
  // machine_auth.rs: top-level `login_files` is [{path, agent, kind}] and `credential_env` is [name].
  if (Array.isArray(v?.login_files)) for (const f of v.login_files) {
    const p = typeof f === "string" ? f : String(f?.path ?? f?.file ?? "");
    if (p) files.push(`${typeof f === "object" && f?.agent ? `${f.agent}:` : ""}${p.split("/").pop()}${typeof f === "object" && f?.kind && f.kind !== "file" ? ` (${f.kind})` : ""}`);
  }
  for (const e of names(v?.credential_env)) env.push(e);
  if (v?.holds_credential === true && !holds.length) holds.push("(machine)");
  return { holds, login_files: files, credential_env: env, raw_keys: Object.keys(v ?? {}).slice(0, 12) };
}

export function authDetail(r: AuthReading): string {
  return `holds a credential: ${r.holds.join(",") || "none"}; login files: ${r.login_files.join(",") || "none"}; credential env: ${r.credential_env.join(",") || "none"}${r.holds.length || r.login_files.length || r.credential_env.length ? "" : ` (keys ${r.raw_keys.join(",") || "none"})`}`;
}

/** G3: a fork is a work VM, which never holds the token. */
export function forkProblem(r: AuthReading): string | null {
  return r.holds.length || r.login_files.length || r.credential_env.length ? `the fork holds a provider login: ${authDetail(r)}` : null;
}

/** A fork worth asking again under the same client key: a machine the platform has not seen yet (404), or a fork
 *  still being made (503 mutation.indeterminate, "retry with the same client key"). */
export function forkRetryable(status: number, body: unknown): boolean {
  if (status === 404) return true;
  const b = body as { code?: unknown; _tag?: unknown } | null;
  return status === 503 && (b?.code === "mutation.indeterminate" || b?._tag === "MachineUnavailable");
}

/** G3 against a parent that holds logins: placeholder login files (no token: a fixed marker string) planted on the
 *  agent VM before its fork, so a fork that copies the disk unscrubbed reads them back. Removed from the parent after. */
export const PLACEHOLDER = "cmux-journey-placeholder-not-a-token";
export const PLANT_LOGINS = `mkdir -p "$HOME/.claude" "$HOME/.codex" && umask 077 && ` +
  `[ ! -e "$HOME/.claude/.credentials.json" ] && [ ! -e "$HOME/.codex/auth.json" ] && ` +
  `printf '{"claudeAiOauth":{"accessToken":"${PLACEHOLDER}"}}' > "$HOME/.claude/.credentials.json" && ` +
  `printf '{"tokens":{"access_token":"${PLACEHOLDER}"}}' > "$HOME/.codex/auth.json" && echo planted`;
/** Only files whose content is the placeholder are removed: a real login the person made is never touched. */
export const UNPLANT_LOGINS = `for f in "$HOME/.claude/.credentials.json" "$HOME/.codex/auth.json"; do grep -q "${PLACEHOLDER}" "$f" 2>/dev/null && rm -f "$f"; done; echo unplanted`;
