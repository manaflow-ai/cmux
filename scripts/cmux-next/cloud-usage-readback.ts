/**
 * `cmux vm usage` against the platform meter on staging (cmux#68203): the CLI's numbers must be the meter's.
 *
 * Signs in as the agent test account (CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD), reads the meter
 * (`cloud.usage.current`) straight from the ops API, runs CMUX_PATH `vm usage --json` on the direct route
 * (CMUX_CLOUD_ACCESS_TOKEN and CMUX_CLOUD_API_URL, no app), then reads the meter again. An open stretch keeps
 * counting between the reads, so each CLI total must lie between the two meter readings. `usage.summary`
 * (the automation meter) is shown beside them. Dollar amounts are printed as "$…"; the token is scrubbed.
 * Writes the side-by-side to GITHUB_STEP_SUMMARY when set. Exit 1 on a mismatch or a failed read.
 */
import { spawnSync } from "node:child_process";
import { appendFileSync } from "node:fs";
import { Api, passwordSignIn, resolveBackend, scrub, STACK } from "./cloud-journey.ts";

const TOTALS = ["vcpu_seconds", "memory_gib_seconds", "stored_gib_seconds"] as const;

/** Every value under a key that names dollars becomes "$…". */
export function redactUsd(value: unknown, dollars = false): unknown {
  if (Array.isArray(value)) return value.map((v) => redactUsd(v, dollars));
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, redactUsd(v, dollars || /usd/i.test(k))]));
  }
  return dollars && value !== null ? "$…" : value;
}

const num = (v: unknown): number => (typeof v === "number" ? v : typeof v === "string" ? Number(v) : NaN);

/** The totals the CLI showed that are not between the meter's two readings. */
export function outsideMeter(before: any, cli: any, after: any): string[] {
  const bad: string[] = [];
  if (cli?.period !== before?.period) bad.push(`period: cli ${cli?.period}, meter ${before?.period}`);
  for (const key of TOTALS) {
    const [lo, mid, hi] = [num(before?.[key]), num(cli?.[key]), num(after?.[key])];
    if (!(Number.isFinite(mid) && mid >= lo - 1e-6 && mid <= hi + 1e-6)) bad.push(`${key}: cli ${cli?.[key]}, meter ${before?.[key]}..${after?.[key]}`);
  }
  return bad;
}

async function main(): Promise<number> {
  const env = process.env;
  const cmux = env.CMUX_PATH;
  const email = env.CMUX_DOGFOOD_STACK_EMAIL;
  const password = env.CMUX_DOGFOOD_STACK_PASSWORD;
  if (!cmux) return fail("CMUX_PATH (this pull request's cmux-tui) is not set");
  if (!email || !password) return fail("no CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD (the agent test account)");
  const backend = resolveBackend(env.TARGET || "staging");
  const { access } = await passwordSignIn(STACK[backend.stack], email, password);
  const secrets = [password, access];
  const api = new Api(backend.api);
  api.bearer = access;

  // cloud.usage.current is a read (server ops/mod.rs Kind::Read): POST /v1/read. /v1/ops answers "unknown mutation" (journey run 46340346679).
  const before = await api.read("cloud.usage.current", {});
  const r = spawnSync(cmux, ["vm", "usage", "--json"], {
    env: { ...env, CMUX_CLOUD_ACCESS_TOKEN: access, CMUX_CLOUD_API_URL: backend.api, CMUX_DOGFOOD_STACK_PASSWORD: "" },
    encoding: "utf8",
    timeout: 120_000,
  });
  const after = await api.read("cloud.usage.current", {});
  const summary = await api.read("usage.summary", {}).catch((e: Error) => ({ unread: scrub(e.message, secrets) }));
  const out = scrub(r.stdout ?? "", secrets);
  if (r.status !== 0) return fail(`cmux vm usage --json exited ${r.status}: ${scrub(r.stderr ?? "", secrets).slice(-1500) || out.slice(-1500)}`);
  let answer: any;
  try {
    answer = JSON.parse(out);
  } catch {
    return fail(`cmux vm usage --json answered no JSON: ${out.slice(-800)}`);
  }
  const cli = answer?.result ?? answer;
  const bad = outsideMeter(before, cli, after);
  const verdict = bad.length === 0 ? "MATCH" : "MISMATCH";
  const block = (title: string, v: unknown) => `**${title}**\n\n\`\`\`json\n${JSON.stringify(redactUsd(v), null, 2)}\n\`\`\`\n`;
  const report = [
    `### cmux vm usage vs the meter (${backend.name}): ${verdict}`,
    "",
    `| total | meter before | cmux vm usage | meter after |`,
    `| --- | --- | --- | --- |`,
    ...TOTALS.map((k) => `| ${k} | ${before?.[k]} | ${cli?.[k]} | ${after?.[k]} |`),
    `| period | ${before?.period} | ${cli?.period} | ${after?.period} |`,
    "",
    ...bad.map((b) => `- ${b}`),
    block("cmux vm usage --json", cli),
    block("cloud.usage.current (before)", before),
    block("usage.summary (automation meter)", summary),
  ].join("\n");
  console.log(scrub(report, secrets));
  if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `${scrub(report, secrets)}\n`);
  return bad.length === 0 ? 0 : 1;
}

function fail(why: string): number {
  console.error(`usage readback: FAIL: ${why}`);
  return 1;
}

if (import.meta.main) process.exit(await main());
