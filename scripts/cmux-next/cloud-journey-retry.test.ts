// The deploy check's two retries (cmuxterm-hq goals/cloud-deploy-checked.md): cloud-journey-ci.sh runs a
// failed journey once more and judges the second run, and db-release's connect waits out a full database.
// No network and no secret: a fake `bun` stands in for cloud-journey.ts, a fake connect for Postgres.
import { describe, expect, it } from "bun:test"
import { chmodSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { connectBusy, connectRetrying, type Sql } from "./release/runner.ts"

const script = join(import.meta.dir, "cloud-journey-ci.sh")

/** Runs cloud-journey-ci.sh with a fake bun whose journey runs exit with RUNS in turn and whose compare exits COMPARE. */
const wrapper = (runs: number[], phase: string, compare = 0, pair: Record<string, string> = { CMUX_DOGFOOD_STACK_EMAIL: "e", CMUX_DOGFOOD_STACK_PASSWORD: "p" }, extra: Record<string, string> = {}) => {
  const dir = mkdtempSync(join(tmpdir(), "journey-retry-"))
  const bin = join(dir, "bin")
  Bun.spawnSync(["mkdir", "-p", bin])
  writeFileSync(join(dir, "runs"), runs.join("\n") + "\n")
  if (extra.JOURNEY_FAKE_JSON) writeFileSync(join(dir, "journey"), extra.JOURNEY_FAKE_JSON)
  // The baseline job's journey.json, which an `after` compare reads (none: a red is red, never regressed).
  if (extra.JOURNEY_FAKE_BASELINE) {
    Bun.spawnSync(["mkdir", "-p", join(dir, "cloud-journey", "baseline-test-team")])
    writeFileSync(join(dir, "cloud-journey", "baseline-test-team", "journey.json"), extra.JOURNEY_FAKE_BASELINE)
  }
  // A journey run writes its summary to --out and takes the next exit code; --compare exits COMPARE. --capacity-only
  // (a red's capacity read, #61877) is no journey run: exit 1, a red of the run's own, never counted as a call.
  // cloud-test-sweep.ts (the probe account's sweep before a prod journey) logs its arguments and exits JOURNEY_FAKE_SWEEP.
  writeFileSync(join(bin, "bun"), `#!/usr/bin/env bash
case "$1" in *cloud-test-sweep.ts) shift; echo "$*" >> "${dir}/sweeps"; echo "sweep order $(wc -l < "${dir}/calls" 2>/dev/null || echo 0)" >> "${dir}/sweeps"; exit ${extra.JOURNEY_FAKE_SWEEP ?? 0};; esac
if [ "$2" = --compare ]; then echo compared; exit ${compare}; fi
if [ "$2" = --capacity-only ]; then exit 1; fi
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
mkdir -p "$out"; code="$(head -n1 "${dir}/runs")"; sed -i.bak 1d "${dir}/runs"
echo "| step | exit $code |" > "$out/summary.md"; cat "${dir}/journey" 2>/dev/null > "$out/journey.json" || echo "{}" > "$out/journey.json"
printf '{"exit": %s}\\n' "$code" > "$out/guest-updater.json"
echo run >> "${dir}/calls"; exit "$code"
`)
  chmodSync(join(bin, "bun"), 0o755)
  const summary = join(dir, "summary.md")
  const r = Bun.spawnSync(["bash", script], {
    env: { PATH: `${bin}:${process.env.PATH}`, TARGET: "staging", JOURNEY_PHASE: phase, RUNNER_TEMP: dir, GITHUB_STEP_SUMMARY: summary,
      ...pair, JOURNEY_RETRY_DELAY_S: "0", ...extra },
  })
  let calls = 0
  try { calls = readFileSync(join(dir, "calls"), "utf8").trim().split("\n").length } catch {}
  const receipt = (suffix: string) => {
    try { return readFileSync(join(dir, "cloud-journey", `${phase ? `${phase}-` : ""}test-team${suffix}`, "guest-updater.json"), "utf8") }
    catch { return null }
  }
  let sweeps = ""
  try { sweeps = readFileSync(join(dir, "sweeps"), "utf8") } catch {}
  return { code: r.exitCode, out: r.stdout.toString(), summary: readFileSync(summary, "utf8"), calls, sweeps, firstReceipt: receipt(".first"), lastReceipt: receipt("") }
}

// Each shell invocation gets its own test deadline. A busy runner can spend most of it on one journey.
describe("cloud-journey-ci.sh retry", () => {
  it("a run that fails once and passes again is a pass, with a warning and both summaries", () => {
    const r = wrapper([1, 0], "after")
    expect(r.calls).toBe(2)
    expect(r.code).toBe(0)
    expect(r.out).toContain("title=Cloud journey retried::")
    expect(r.out).toContain("title=Cloud journey verdict::target=staging result=pass")
    expect(r.summary).toContain("first run, failed; run again")
    expect(JSON.parse(r.firstReceipt!)).toEqual({ exit: 1 })
    expect(JSON.parse(r.lastReceipt!)).toEqual({ exit: 0 })
  })
  it("a run that passes first is never run again", () => {
    const r = wrapper([0], "after")
    expect(r.calls).toBe(1)
    expect(r.out).not.toContain("retried")
    expect(r.out).toContain("result=pass")
  })
  it("a run that fails twice is red", () => {
    expect(wrapper([1, 1], "").out).toContain("result=red")
  })
  it("a new failure against a passing baseline requests rollback", () => {
    const baseline = { JOURNEY_FAKE_BASELINE: JSON.stringify({ steps: [{ step: "reply", status: "pass", ms: 1 }] }) }
    const r = wrapper([1, 1], "after", 3, undefined, baseline)
    expect(r.calls).toBe(2)
    expect(r.code).toBe(3)
    expect(r.out).toContain("result=regressed")
  })
  it("a failure without a baseline stays red without requesting rollback", () => {
    const lone = wrapper([1, 1], "after", 3)
    expect(lone.code).toBe(1)
    expect(lone.out).toContain("result=red")
    expect(lone.out).toContain("has no baseline journey")
  })
})

// Run 45708085975 (cmux-vm staging unproven, 2026-11-25): the run page said only "Process completed with exit code 1";
// each failed step of a red run's final attempt is now an error annotation, a pass and a flake that passed write none.
describe("cloud-journey-ci.sh failed-step annotations", () => {
  const steps = JSON.stringify({ steps: [
    { step: "create machine", status: "pass", ms: 1, detail: "vm_1" },
    { step: "turn after resume", status: "fail", ms: 12240, detail: "acp wait exit 1: Claude is not signed in here.\n100% sure" },
    { step: "delete (cleanup)", status: "fail", ms: 9, detail: "mutation.indeterminate" },
  ] })
  it("a red names each failed step and its detail, escaped to one line", () => {
    const r = wrapper([1, 1], "", 0, undefined, { JOURNEY_FAKE_JSON: steps })
    expect(r.out).toContain("::error title=Cloud journey failed::target=staging test-team: turn after resume :: acp wait exit 1: Claude is not signed in here. 100%25 sure")
    expect(r.out).toContain("::error title=Cloud journey failed::target=staging test-team: delete (cleanup) :: mutation.indeterminate")
    expect(r.out).not.toContain("create machine ::")
    expect(r.out).toContain("result=red")
  })
  it("a red with no readable journey.json still says so", () => {
    expect(wrapper([1, 1], "", 0, undefined, { JOURNEY_FAKE_JSON: "not json" }).out).toContain("no failed step recorded")
  })
  it("a first pass annotates nothing", () => {
    const r = wrapper([0], "", 0, undefined, { JOURNEY_FAKE_JSON: steps })
    expect(r.code).toBe(0)
    expect(r.calls).toBe(1)
    expect(r.out).not.toContain("Cloud journey failed")
  })
  it("a passing retry annotates nothing", () => {
    const r = wrapper([1, 0], "", 0, undefined, { JOURNEY_FAKE_JSON: steps })
    expect(r.code).toBe(0)
    expect(r.calls).toBe(2)
    expect(r.out).not.toContain("Cloud journey failed")
  })
})

// Run 45874526877: a 1702 s first pass in a 32 min step, so the retry was killed 3 min in and the job ended with no
// verdict. Under JOURNEY_DEADLINE_EPOCH a retry runs only when another run as long fits, and a run is stopped first.
describe("cloud-journey-ci.sh under a deadline", () => {
  const now = () => Math.floor(Date.now() / 1000)
  it("reports red without starting when even the first run cannot fit", () => {
    // 60 s left less the 120 s tail: nothing fits, so not even the first run starts.
    const r = wrapper([1, 0], "", 0, undefined, { JOURNEY_DEADLINE_EPOCH: String(now() + 60) })
    expect(r.calls).toBe(0)
    expect(r.code).toBe(1)
    expect(r.out).toContain("result=red")
  })
  it("keeps the first failure when the retry cannot fit before the deadline", () => {
    const tight = wrapper([1, 0], "", 0, undefined, { JOURNEY_DEADLINE_EPOCH: String(now() + 140), JOURNEY_RETRY_DELAY_S: "30" })
    expect(tight.calls).toBe(1)
    expect(tight.code).toBe(1)
    expect(tight.out).toContain("title=Cloud journey not retried::")
    expect(tight.out).toContain("result=red")
  })
  it("retries as before when the time left holds another run", () => {
    const r = wrapper([1, 0], "", 0, undefined, { JOURNEY_DEADLINE_EPOCH: String(now() + 3600) })
    expect(r.calls).toBe(2)
    expect(r.code).toBe(0)
    expect(r.out).toContain("result=pass")
  })
})

// cmuxterm-hq ARCHITECTURE-2026-11 M1b: JOURNEY_RUST=1 runs the journey's core again on the shipped client,
// `cmux cloud journey` in CMUX_PATH, retried once like the TS run; its red is the job's red, and the summary
// ends with both drivers' times for the steps they share.
describe("cloud-journey-ci.sh with the Rust driver", () => {
  const rustRun = (rustRuns: number[]) => {
    const dir = mkdtempSync(join(tmpdir(), "journey-rust-"))
    const bin = join(dir, "bin")
    Bun.spawnSync(["mkdir", "-p", bin])
    writeFileSync(join(dir, "rust-runs"), rustRuns.join("\n") + "\n")
    const steps = (ms: number) => JSON.stringify({ steps: [{ step: "create machine", status: "pass", ms, detail: "" }, { step: "listed", status: "pass", ms: 5, detail: "" }] })
    writeFileSync(join(bin, "bun"), `#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
mkdir -p "$out"; echo "| ts |" > "$out/summary.md"; echo '${steps(900)}' > "$out/journey.json"
`)
    writeFileSync(join(bin, "cmux"), `#!/usr/bin/env bash
echo "$*" >> "${dir}/rust-calls"
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
mkdir -p "$out"; code="$(head -n1 "${dir}/rust-runs")"; sed -i.bak 1d "${dir}/rust-runs"
echo "| rust exit $code |" > "$out/summary.md"; echo '${steps(700)}' > "$out/journey.json"; exit "$code"
`)
    chmodSync(join(bin, "bun"), 0o755)
    chmodSync(join(bin, "cmux"), 0o755)
    const summary = join(dir, "summary.md")
    const r = Bun.spawnSync(["bash", script], {
      env: { PATH: `${bin}:${process.env.PATH}`, TARGET: "staging", RUNNER_TEMP: dir, GITHUB_STEP_SUMMARY: summary,
        CMUX_DOGFOOD_STACK_EMAIL: "e", CMUX_DOGFOOD_STACK_PASSWORD: "p", JOURNEY_RETRY_DELAY_S: "0",
        JOURNEY_RUST: "1", CMUX_PATH: join(bin, "cmux"), JOURNEY_MODEL: "stub" },
    })
    const calls = readFileSync(join(dir, "rust-calls"), "utf8").trim().split("\n")
    return { code: r.exitCode, out: r.stdout.toString(), summary: readFileSync(summary, "utf8"), calls }
  }
  it("runs cmux cloud journey after the TS run and shows both drivers' shared steps", () => {
    const r = rustRun([0])
    expect(r.code).toBe(0)
    expect(r.calls).toHaveLength(1)
    expect(r.calls[0]).toContain("cloud journey --backend staging --out ")
    expect(r.calls[0]).toContain("--model-stub ")
    expect(r.summary).toContain("test-team, Rust driver (cmux cloud journey)")
    expect(r.summary).toContain("| create machine | 900 | 700 |")
    expect(r.summary).toContain("| **total** | **905** | **705** |")
  })
  it("a Rust run that fails twice is the job's red", () => {
    const red = rustRun([1, 1])
    expect(red.calls).toHaveLength(2)
    expect(red.code).toBe(1)
    expect(red.out).toContain("result=red")
  })
  it("accepts a Rust run that passes on retry", () => {
    const retried = rustRun([1, 0])
    expect(retried.code).toBe(0)
    expect(retried.out).toContain("(Rust driver) failed once")
  })
})

// cmuxterm-hq#8702: backend.yml journey-preview read a pair its environment did not hold, so both PR journeys
// skipped for days with a green check. An empty pair is an error now, and every workflow's Stack pair is one its
// job can read.
describe("cloud-journey-ci.sh with no agent test account", () => {
  it("fails with a not-run verdict instead of skipping", () => {
    const r = wrapper([0], "", 0, {})
    expect(r.calls).toBe(0)
    expect(r.code).toBe(1)
    expect(r.out).toContain("::error title=Cloud journey cannot run::")
    expect(r.out).toContain("title=Cloud journey verdict::target=staging result=not-run")
  })
  it("allows a baseline to exit successfully with an account error", () => {
    const baseline = wrapper([0], "baseline", 0, { CMUX_DOGFOOD_STACK_EMAIL: "e" })
    expect(baseline.calls).toBe(0)
    expect(baseline.code).toBe(0)
    expect(baseline.out).toContain("::error title=Cloud journey cannot run::")
  })
})

// cmux-vm.yml run 48857611300 (2026-12-11 19:23Z, and 48860128079 after it): journey-production went red on both
// attempts at the capacity preflight, quota_machines held 80/80 on the production probe account, 0 leaving soon:
// Cloud chat leases left on that account, 16 of them paused or idle past 6 h, which only cloud-prod-test-sweep.yml
// deletes and nothing had run it since 12-10. The prod journey now runs that sweep first, the way the HQ app-chat
// probe sweeps before its first row (cmuxterm-hq docs/handbook/probe-leaks-what-it-creates.md).
describe("cloud-journey-ci.sh sweeps the production probe account before a prod journey", () => {
  const prod = { TARGET: "prod", GITHUB_ACTIONS: "true", CMUX_SWEEP_ENVIRONMENT: "cmux-next-cloud-journey" }
  it("runs the probe-account sweep (6 h floor, not a dry run) before the first journey run", () => {
    const r = wrapper([0], "", 0, undefined, prod)
    expect(r.sweeps).toContain("--backend prod --production-probe-account --min-age-hours 6")
    expect(r.sweeps).not.toContain("--dry-run")
    expect(r.sweeps).toContain("sweep order 0")
    expect(r.calls).toBe(1)
    expect(r.code).toBe(0)
    expect(r.out).toContain("result=pass")
  })
  it("a sweep that fails is a warning, never the journey's red", () => {
    const r = wrapper([0], "", 0, undefined, { ...prod, JOURNEY_FAKE_SWEEP: "1" })
    expect(r.sweeps).toContain("--production-probe-account")
    expect(r.code).toBe(0)
    expect(r.out).toContain("title=Cloud journey sweep::")
    expect(r.out).toContain("result=pass")
  })
  it("skips the sweep outside production", () => {
    expect(wrapper([0], "", 0, undefined, { GITHUB_ACTIONS: "true", CMUX_SWEEP_ENVIRONMENT: "cmux-next-cloud-journey" }).sweeps).toBe("")
  })
  it("skips the sweep outside the probe account's environment", () => {
    expect(wrapper([0], "", 0, undefined, { TARGET: "prod" }).sweeps).toBe("")
  })
})

describe("cmux-vm.yml journey-production runs in the probe account's sweep environment", () => {
  it("sets CMUX_SWEEP_ENVIRONMENT on the prod journey step, in the cmux-next-cloud-journey environment", () => {
    const yml = readFileSync(join(import.meta.dir, "../../.github/workflows/cmux-vm.yml"), "utf8")
    const job = yml.slice(yml.indexOf("\n  journey-production:"), yml.indexOf("run: bash scripts/cmux-next/cloud-journey-ci.sh", yml.indexOf("\n  journey-production:")))
    expect(job).toContain("name: cmux-next-cloud-journey")
    expect(job).toContain("TARGET: prod")
    expect(job).toContain("CMUX_SWEEP_ENVIRONMENT: cmux-next-cloud-journey")
  })
})

describe("every workflow reads a Stack pair its job can see", () => {
  // The *_STACK_EMAIL/_PASSWORD secrets GitHub lists (names only) for this repository and for each environment, as of
  // 2026-11-10. An environment's job also sees the repository's. A new pair is added here when it is sealed
  // (cloud-capture-provision.yml), so a misnamed one fails this test instead of an empty pair skipping a journey.
  const repository = ["CMUX_DOGFOOD_STACK_EMAIL", "CMUX_DOGFOOD_STACK_PASSWORD"]
  const held: Record<string, string[]> = {
    "cmux-next-vm-image-dev": ["CMUX_DOGFOOD_STACK_EMAIL", "CMUX_DOGFOOD_STACK_PASSWORD", "CMUX_DOGFOOD_GUEST_STACK_EMAIL", "CMUX_DOGFOOD_GUEST_STACK_PASSWORD"],
    // CMUX_STAGING_STACK_*: the staging journey account, sealed here by cloud_capture_provision.py (target journey).
    "cmux-next-cloud-journey": ["CMUX_DOGFOOD_STACK_EMAIL", "CMUX_DOGFOOD_STACK_PASSWORD", "CMUX_STAGING_STACK_EMAIL", "CMUX_STAGING_STACK_PASSWORD"],
    // The development agent test account machine-vault-e2e.yml suite=billing reads (its header lists what the environment holds; #40356).
    "billing-e2e": ["CMUX_UITEST_STACK_EMAIL", "CMUX_UITEST_STACK_PASSWORD"],
  }
  const workflows = join(import.meta.dir, "../../.github/workflows")
  it("names only pairs that exist", () => {
    const wrong: string[] = []
    for (const file of readdirSync(workflows).filter((name) => /\.ya?ml$/.test(name))) {
      const doc = Bun.YAML.parse(readFileSync(join(workflows, file), "utf8")) as { jobs?: Record<string, { uses?: string; environment?: string | { name?: string } }> }
      for (const [id, job] of Object.entries(doc?.jobs ?? {})) {
        // A reusable workflow's caller only passes secrets on; the called workflow's own jobs are checked.
        if (job.uses) continue
        const environment = typeof job.environment === "string" ? job.environment : job.environment?.name ?? ""
        if (environment.includes("${{")) continue
        const visible = new Set([...repository, ...(held[environment] ?? [])])
        for (const [, name] of JSON.stringify(job).matchAll(/secrets\.([A-Z0-9_]*_STACK_(?:EMAIL|PASSWORD))\b/g)) {
          if (!visible.has(name)) wrong.push(`${file} ${id} (${environment || "no environment"}): ${name}`)
        }
      }
    }
    // Missing until a production pair is sealed to cmux-vm-production (cmuxterm-hq#8702): its journeys around a
    // deploy end as not-run with an error annotation, and cmux-vm.yml's journey-production job proves the deploy.
    // The Accounts NIGHTLY probe's own pair (#60284: "dependent on ... dedicated probe secrets"), not sealed to
    // cmux-next-cloud-journey yet; its job maps it to CMUX_UITEST_STACK_*. Sealed, it moves into `held` above.
    const awaited = new Set([
      ...["CMUX_JOURNEY_PROD_STACK_EMAIL", "CMUX_JOURNEY_PROD_STACK_PASSWORD"].map((name) => `cmux-vm.yml deploy-production (cmux-vm-production): ${name}`),
      ...["CMUX_ACCOUNTS_PROBE_STACK_EMAIL", "CMUX_ACCOUNTS_PROBE_STACK_PASSWORD"].map((name) => `accounts-nightly-probe.yml probe (cmux-next-cloud-journey): ${name}`),
    ])
    expect(wrong.filter((line) => !awaited.has(line))).toEqual([])
  })
})

describe("db-release connect retry", () => {
  const fake = { query: async () => [], end: async () => {} } as Sql
  const busy = Object.assign(new Error("remaining connection slots are reserved for roles with the SUPERUSER attribute"), { code: "53300" })
  it("waits out a full database", async () => {
    let n = 0
    const waits: number[] = []
    const sql = await connectRetrying(async () => { if (n++ < 2) throw busy; return fake }, "u", [1, 2, 3], async (ms) => { waits.push(ms) }, () => {})
    expect(sql).toBe(fake)
    expect(waits).toEqual([1, 2])
  })
  it("gives up after its waits, and never retries another error", async () => {
    await expect(connectRetrying(async () => { throw busy }, "u", [1], async () => {}, () => {})).rejects.toThrow("connection slots")
    let n = 0
    const denied = Object.assign(new Error("password authentication failed"), { code: "28P01" })
    await expect(connectRetrying(async () => { n++; throw denied }, "u", [1, 2], async () => {}, () => {})).rejects.toThrow("password")
    expect(n).toBe(1)
    expect(connectBusy({ code: "57P03" })).toBe(true)
    expect(connectBusy(null)).toBe(false)
  })
})
