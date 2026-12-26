import { afterAll, describe, expect } from "bun:test";
import { concurrentTest as test } from "./helpers/concurrent-test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { bakeOptionsFromArgv } from "../scripts/cmux-vm-image/bake";
import { runChild } from "./helpers/run-child";

// .github/workflows/cloud-vm-image-bake.yml runs only on dispatch and spends Freestyle
// resources, so its scripts are exercised here: each step's run script runs under bash with
// `bun` replaced by a stub that records its argv, and the step's env evaluated for the inputs.

type Step = { name?: string; id?: string; if?: string; env?: Record<string, string>; run?: string };
type Workflow = {
  on: { workflow_dispatch: { inputs: Record<string, { type: string; default: unknown }> } };
  jobs: { bake: { env: Record<string, string>; steps: Step[]; environment: string } };
};

const workflowText = readFileSync(new URL("../../.github/workflows/cloud-vm-image-bake.yml", import.meta.url), "utf8");
// Bun's YAML parser; web/tests are typed by tests/bun-test.d.ts, which has no Bun global.
const { YAML } = (globalThis as unknown as { Bun: { YAML: { parse(text: string): unknown } } }).Bun;
const workflow = YAML.parse(workflowText) as Workflow;
const job = workflow.jobs.bake;
const step = (name: string) => {
  const found = job.steps.find((s) => s.name === name);
  if (!found?.run) throw new Error(`no run step ${name}`);
  return found;
};

type Inputs = { mode: string; clones: string; keep_snapshot: boolean; probes: boolean; agent_tools: boolean; team_vm: boolean; dev_tree: boolean; dev_snapshot?: string; layered?: boolean; large_image?: boolean; roll?: boolean };
const BASE: Inputs = { mode: "bake", clones: "2", keep_snapshot: true, probes: false, agent_tools: true, team_vm: false, dev_tree: false };
const PROD_COPY: Inputs = { mode: "prod-copy", clones: "2", keep_snapshot: false, probes: false, agent_tools: true, team_vm: false, dev_tree: false, dev_snapshot: `sh-${"3".repeat(32)}` };

/** The id the bun stub prints as the large image's (bake.ts --large). */
const LARGE_SNAPSHOT = `sh-${"a".repeat(32)}`;

type EvalContext = { inputs: Inputs; out: string; snapshot: string; key: string; plan: Record<string, string>; missing?: string; smokePassed?: boolean; smokeOutcome?: string };

/** The two expressions of the run's cleanup step ("Delete everything this run created"), or undefined for any other. */
function evaluateCleanup(expr: string, ctx: EvalContext): string | undefined {
  const bake = ctx.inputs.mode === "bake" && !ctx.inputs.dev_tree;
  // Keep the snapshot only after a passed smoke (and probes, when they ran: these tests run none).
  if (expr === "inputs.keep_snapshot && inputs.mode == 'bake' && steps.smoke.outcome == 'success' && (!inputs.dev_tree || steps.first_build.outcome == 'success') && (!(inputs.agent_tools && inputs.probes) || steps.agent_tools_probe.outcome == 'success') && '--keep-snapshot' || ''") {
    return bake && ctx.inputs.keep_snapshot && ctx.smokePassed && !ctx.inputs.probes ? "--keep-snapshot" : "";
  }
  if (expr === "inputs.layered && !inputs.dev_tree && inputs.mode == 'bake' && 'true' || ''") return bake && ctx.inputs.layered ? "true" : "";
  return undefined;
}

/** Evaluates the expression forms this workflow uses in env values. */
function evaluate(value: string, ctx: EvalContext): string {
  return value.replace(/\$\{\{\s*(.+?)\s*\}\}/g, (_, expr: string) => {
    const cleanup = evaluateCleanup(expr, ctx);
    if (cleanup !== undefined) return cleanup;
    if (expr === "(inputs.team_vm || inputs.dev_tree || inputs.probes) && 'set' || ''") return ctx.inputs.team_vm || ctx.inputs.dev_tree || ctx.inputs.probes ? "set" : "";
    if (expr === "secrets.FREESTYLE_API_KEY != '' && 'yes' || ''") return ctx.key ? "yes" : "";
    const presence = expr.match(/^secrets\.(CMUX_UITEST_STACK_EMAIL|CMUX_UITEST_STACK_PASSWORD) != '' && 'yes' \|\| ''$/);
    if (presence) return ctx.missing === presence[1] ? "" : "yes";
    const plan = expr.match(/^steps\.plan\.outputs\.(\w+)$/);
    if (plan) return ctx.plan[plan[1]!] ?? "";
    if (expr === "(inputs.layered && !inputs.dev_tree) && '60' || '120'") return ctx.inputs.layered && !ctx.inputs.dev_tree ? "60" : "120";
    const ternary = expr.match(/^inputs\.(\w+) && '([^']*)' \|\| '([^']*)'$/);
    if (ternary) return ctx.inputs[ternary[1] as keyof Inputs] ? ternary[2]! : ternary[3]!;
    const input = expr.match(/^inputs\.(\w+)$/);
    if (input) return String(ctx.inputs[input[1] as keyof Inputs]);
    const fixed: Record<string, string> = {
      "github.workspace": path.dirname(ctx.out),
      "github.server_url": "https://github.com",
      "github.repository": "manaflow-ai/cmux",
      "github.run_id": "4242",
      "github.run_attempt": "1",
      "github.sha": "abc123def456",
      "env.TAG": `ci-${ctx.inputs.team_vm ? "team-" : ""}4242-1`,
      "steps.smoke.outcome": ctx.smokeOutcome ?? "success",
      "secrets.FREESTYLE_API_KEY": ctx.key,
      "steps.bake.outputs.snapshot": ctx.snapshot,
      "steps.bake.outputs.large_snapshot": LARGE_SNAPSHOT,
      "steps.prod_bake.outputs.snapshot": ctx.snapshot,
    };
    if (expr in fixed) return fixed[expr]!;
    throw new Error(`unhandled expression ${expr}`);
  });
}

async function runStep(name: string, inputs: Inputs, dir: string, snapshot = "sh-test", extra: { key?: string; plan?: Record<string, string>; ref?: string; bunOut?: string; missing?: string; smokePassed?: boolean; smokeOutcome?: string } = {}) {
  const out = path.join(dir, "cmux-vm-image-out");
  const bin = path.join(dir, "bin");
  mkdirSync(bin, { recursive: true });
  const stub = path.join(bin, "bun");
  writeFileSync(stub, `#!/usr/bin/env bash\nprintf '%s\\n' "$*" >> "${path.join(dir, "bun.argv")}"\n[ -z "$FREESTYLE_API_KEY_FILE" ] || echo "key-in-env=$(env | grep -c s3cr3t || true) file-mode=$(stat -c %a "$FREESTYLE_API_KEY_FILE" 2>/dev/null || stat -f %Lp "$FREESTYLE_API_KEY_FILE")" >> "${path.join(dir, "bun.env")}"\ncase "$1" in *bake.ts) echo "IMAGE_ID ${snapshot}"; case " $* " in *" --large "*) echo "LARGE_IMAGE_ID ${LARGE_SNAPSHOT}";; esac;; *prod-copy.ts) [ "$2" != plan ] || printf '%b' '${extra.bunOut ?? ""}';; esac\n`);
  chmodSync(stub, 0o755);
  const ctx = { inputs, out, snapshot, key: extra.key ?? "", plan: extra.plan ?? {}, missing: extra.missing, smokePassed: extra.smokePassed, smokeOutcome: extra.smokeOutcome };
  const env: Record<string, string> = { HOME: dir, PATH: `${bin}:${process.env.PATH}`, GITHUB_OUTPUT: path.join(dir, "github-output"), GITHUB_SHA: "0123456789abcdef0123456789abcdef01234567", GITHUB_REF: extra.ref ?? "refs/heads/feat-cmux-next", RUNNER_TEMP: dir };
  for (const [k, v] of Object.entries(job.env)) env[k] = evaluate(v, ctx);
  for (const [k, v] of Object.entries(step(name).env ?? {})) env[k] = evaluate(v, ctx);
  const result = await runChild("bash", ["-e", "-c", step(name).run!], { env, cwd: dir });
  const argv = (() => {
    try {
      return readFileSync(path.join(dir, "bun.argv"), "utf8").trim().split("\n");
    } catch {
      return [];
    }
  })();
  return { result, argv, env, out };
}

const dirs: string[] = [];
afterAll(() => {
  for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
});

describe("cloud-vm-image-bake.yml", () => {
  test("Cloud Native bakes require the desktop closure and default it on", () => {
    expect(workflow.on.workflow_dispatch.inputs.agent_tools).toMatchObject({ type: "boolean", default: true });
    expect((workflow.on as unknown as { workflow_call: { inputs: Record<string, { default: unknown }> } }).workflow_call.inputs.agent_tools).toMatchObject({ default: true });
    const required = job.steps.find((s) => s.name === "Require the Cloud desktop closure");
    expect(required?.if).toBe("inputs.mode != 'prod-copy' && !inputs.agent_tools");
    expect(required?.run).toContain("agent_tools is required");
  });

  test("there is no Native receiver image: no input and no bake flag", () => {
    expect(workflow.on.workflow_dispatch.inputs).not.toHaveProperty("native_receiver");
    expect((workflow.on as unknown as { workflow_call: { inputs: Record<string, unknown> } }).workflow_call.inputs).not.toHaveProperty("native_receiver");
    expect(bakeOptionsFromArgv(["bun", "bake.ts", "--tag", "t"])).not.toHaveProperty("nativeReceiver");
  });

  test("layered is the default; it defers the inventory to beside the smoke; a dev tree bake stays a full bake", async () => {
    expect(workflow.on.workflow_dispatch.inputs.layered).toMatchObject({ type: "boolean", default: true });
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-layered-"));
    dirs.push(dir);
    const inputs = { ...BASE, layered: true };
    const bake = await runStep("Bake", inputs, dir);
    expect(bake.result.status).toBe(0);
    expect(bake.argv.at(-1)).toBe(`../images/cmux-vm/bake.ts --tag ci-4242-1 --out-dir ${bake.out} --agent-tools --layered --defer-inventory`);
    writeFileSync(path.join(bake.out, "bake-x.json"), JSON.stringify({ name: "x", inventoryVmId: "vm-1" }));
    const smoke = await runStep("Smoke", inputs, dir);
    expect(smoke.result.status).toBe(0);
    expect(smoke.argv.some((a) => a.startsWith("../images/cmux-vm/inventory.ts --out-dir"))).toBe(true);
    expect(smoke.argv.some((a) => a.startsWith("../images/cmux-vm/smoke.ts") && a.includes("--idle-seconds 60 "))).toBe(true);
    const dir2 = mkdtempSync(path.join(tmpdir(), "cmux-layered-devtree-"));
    dirs.push(dir2);
    const devTree = await runStep("Bake", { ...inputs, dev_tree: true }, dir2);
    expect(devTree.argv.at(-1)).toBe(`../images/cmux-vm/bake.ts --tag ci-4242-1 --out-dir ${devTree.out} --agent-tools --dev-tree`);
    const devTreeSmoke = await runStep("Smoke", { ...inputs, dev_tree: true }, dir2);
    expect(devTreeSmoke.argv.some((a) => a.startsWith("../images/cmux-vm/smoke.ts") && a.includes("--idle-seconds 120 "))).toBe(true);
  });

  test("a first-session probe, an image roll's bake and a PR's canary queue apart from the bakes; bakes keep one queue per ref", () => {
    const group = String((workflow as unknown as { concurrency: { group: string } }).concurrency.group);
    // A canary runs on pull_request_target, whose ref is feat-cmux-next: without its own suffix it would take a dispatched bake's pending slot.
    expect(group).toBe("cloud-vm-image-bake-${{ github.ref }}${{ inputs.mode == 'first-session' && '-probe' || '' }}${{ inputs.roll && '-roll' || '' }}${{ inputs.canary_pr && format('-canary-{0}', inputs.canary_pr) || '' }}");
    expect((workflow as unknown as { concurrency: { "cancel-in-progress": boolean } }).concurrency["cancel-in-progress"]).toBe(false);
  });

  // The pre-merge canary (cloud-vm-image-canary.yml) runs this trusted base checkout and takes from the PR head
  // only the lock and the guest payload, regular files only; runner code stays the base's.
  describe("Take the PR's guest payload (pre-merge canary)", () => {
    const git = async (cwd: string, ...args: string[]) => {
      const r = await runChild("git", ["-c", "user.name=t", "-c", "user.email=t@invalid", "-c", "init.defaultBranch=main", ...args], { cwd });
      if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.error?.message ?? r.stderr}`);
      return r.stdout.trim();
    };
    /** A base checkout with origin holding refs/pull/7/head; `change` edits the PR head's tree. */
    async function setup(change: (head: string) => void) {
      const dir = mkdtempSync(path.join(tmpdir(), "cmux-canary-"));
      dirs.push(dir);
      const work = path.join(dir, "work");
      mkdirSync(path.join(work, "images/cmux-vm/guest"), { recursive: true });
      mkdirSync(path.join(work, "web/scripts/cmux-vm-image"), { recursive: true });
      mkdirSync(path.join(work, "web/services/vms/images/devbox"), { recursive: true });
      writeFileSync(path.join(work, "images/cmux-vm/inputs.lock.json"), '{"v":1}\n');
      writeFileSync(path.join(work, "images/cmux-vm/guest/clean.py"), "base\n");
      writeFileSync(path.join(work, "images/cmux-vm/guest/gone.py"), "base\n");
      writeFileSync(path.join(work, "web/scripts/cmux-vm-image/bake.ts"), "base\n");
      writeFileSync(path.join(work, "web/services/vms/images/devbox/Dockerfile"), "ARG CMUX_IMAGE_CLAUDE_CODE_VERSION=2.1.299\n");
      await git(dir, "init", "-q", "work");
      await git(work, "add", "-A");
      await git(work, "commit", "-q", "-m", "base");
      const base = await git(work, "rev-parse", "HEAD");
      await git(dir, "clone", "-q", "--bare", "work", "origin.git");
      await git(dir, "clone", "-q", "origin.git", "head");
      const head = path.join(dir, "head");
      change(head);
      await git(head, "add", "-A");
      await git(head, "commit", "-q", "-m", "pr");
      const sha = await git(head, "rev-parse", "HEAD");
      await git(head, "push", "-q", "origin", "HEAD:refs/pull/7/head");
      await git(work, "remote", "add", "origin", path.join(dir, "origin.git"));
      return { dir, work, base, sha };
    }
    async function run(work: string, env: Record<string, string>) {
      const s = job.steps.find((x) => x.name === "Take the PR's guest payload (pre-merge canary)")!;
      const summary = path.join(work, "..", "summary.md");
      return runChild("bash", ["-e", "-c", s.run!], {
        cwd: work,
        env: { HOME: path.dirname(work), PATH: process.env.PATH!, GITHUB_STEP_SUMMARY: summary, GITHUB_SHA: "0".repeat(40), MODE: "bake", ROLL: "", KEEP: "", PR: "7", ...env },
      });
    }

    test("is gated on canary_head_sha, and its inputs default empty", () => {
      const s = job.steps.find((x) => x.name === "Take the PR's guest payload (pre-merge canary)")!;
      expect(s.if).toBe("inputs.canary_head_sha != ''");
      const call = (workflow.on as unknown as { workflow_call: { inputs: Record<string, { default: unknown }> } }).workflow_call.inputs;
      expect(call.canary_pr).toMatchObject({ default: "" });
      expect(call.canary_head_sha).toMatchObject({ default: "" });
      expect(workflow.on.workflow_dispatch.inputs).not.toHaveProperty("canary_head_sha");
    });

    test("takes the PR's lock and guest files, deletions included, and keeps the base's runner code", async () => {
      const { work, base, sha } = await setup((head) => {
        writeFileSync(path.join(head, "images/cmux-vm/inputs.lock.json"), '{"v":2}\n');
        writeFileSync(path.join(head, "images/cmux-vm/guest/clean.py"), "pr\n");
        rmSync(path.join(head, "images/cmux-vm/guest/gone.py"));
        writeFileSync(path.join(head, "web/scripts/cmux-vm-image/bake.ts"), "pr code\n");
        writeFileSync(path.join(head, "images/cmux-vm/chief-not-payload"), "outside\n");
        mkdirSync(path.join(head, "images/cmux-vm/net-baseline"), { recursive: true });
        writeFileSync(path.join(head, "images/cmux-vm/net-baseline/new.sh"), "added\n");
        mkdirSync(path.join(head, "web/services/vms/images/devbox"), { recursive: true });
        writeFileSync(path.join(head, "web/services/vms/images/devbox/Dockerfile"), "ARG CMUX_IMAGE_CLAUDE_CODE_VERSION=2.1.335\n");
      });
      const r = await run(work, { HEAD_SHA: sha });
      expect(r.status).toBe(0);
      expect(await git(work, "rev-parse", "HEAD~1")).toBe(base);
      expect(readFileSync(path.join(work, "images/cmux-vm/inputs.lock.json"), "utf8")).toBe('{"v":2}\n');
      expect(readFileSync(path.join(work, "images/cmux-vm/guest/clean.py"), "utf8")).toBe("pr\n");
      expect(await git(work, "ls-files", "images/cmux-vm/guest")).toBe("images/cmux-vm/guest/clean.py");
      expect(readFileSync(path.join(work, "web/scripts/cmux-vm-image/bake.ts"), "utf8")).toBe("base\n");
      expect(readFileSync(path.join(work, "images/cmux-vm/net-baseline/new.sh"), "utf8")).toBe("added\n");
      expect(readFileSync(path.join(work, "web/services/vms/images/devbox/Dockerfile"), "utf8")).toBe("ARG CMUX_IMAGE_CLAUDE_CODE_VERSION=2.1.335\n");
      expect(existsSync(path.join(work, "images/cmux-vm/chief-not-payload"))).toBe(false);
      expect(await git(work, "status", "--porcelain")).toBe("");
    });

    test("refuses a symlink in the payload", async () => {
      const { work, sha } = await setup((head) => {
        rmSync(path.join(head, "images/cmux-vm/guest/clean.py"));
        symlinkSync("/proc/self/environ", path.join(head, "images/cmux-vm/guest/clean.py"));
      });
      const r = await run(work, { HEAD_SHA: sha });
      expect(r.status).not.toBe(0);
      expect(r.stdout + r.stderr).toContain("not regular files");
    });

    test("refuses a head the PR moved past, a kept or rolled image, and a bad sha", async () => {
      const { work, sha } = await setup((head) => writeFileSync(path.join(head, "images/cmux-vm/guest/clean.py"), "pr\n"));
      expect((await run(work, { HEAD_SHA: "f".repeat(40) })).status).not.toBe(0);
      expect((await run(work, { HEAD_SHA: sha, KEEP: "true" })).status).not.toBe(0);
      expect((await run(work, { HEAD_SHA: sha, ROLL: "true" })).status).not.toBe(0);
      expect((await run(work, { HEAD_SHA: "main" })).status).not.toBe(0);
    });
  });

  test("team_vm is a boolean input that defaults to off", () => {
    expect(workflow.on.workflow_dispatch.inputs.team_vm).toMatchObject({ type: "boolean", default: false });
  });

  test("dev_tree is a boolean input that defaults to off; bake.ts --dev-tree is dev only", () => {
    expect(workflow.on.workflow_dispatch.inputs.dev_tree).toMatchObject({ type: "boolean", default: false });
    expect(bakeOptionsFromArgv(["bun", "bake.ts", "--tag", "t"]).devTree).toBe(false);
    expect(bakeOptionsFromArgv(["bun", "bake.ts", "--tag", "t", "--dev-tree"]).devTree).toBe(true);
    expect(() => bakeOptionsFromArgv(["bun", "bake.ts", "--tag", "t", "--dev-tree", "--promotion"])).toThrow(/dev snapshots only/);
  });

  test("dev_tree=true: bake.ts gets --dev-tree, the after measurement runs on the baked snapshot, the candidate records it", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-bake-workflow-"));
    dirs.push(dir);
    const inputs = { ...BASE, dev_tree: true };
    const bake = await runStep("Bake", inputs, dir);
    expect(bake.result.status).toBe(0);
    expect(bake.argv.at(-1)).toBe(`../images/cmux-vm/bake.ts --tag ci-4242-1 --out-dir ${bake.out} --agent-tools --dev-tree`);
    const after = await runStep("First build after", inputs, dir);
    expect(after.result.status).toBe(0);
    expect(after.argv.at(-1)).toBe(`../images/cmux-vm/first-build.ts --mode after --snapshot sh-test --tag ci-4242-1 --ref 0123456789abcdef0123456789abcdef01234567 --out-dir ${after.out}`);
    writeFileSync(path.join(bake.out, "bake-cmuxnp-dev-vmimg-ci-4242-1.json"), JSON.stringify({ name: "cmuxnp-dev-vmimg-ci-4242-1", lockSha256: "f".repeat(64) }));
    writeFileSync(path.join(bake.out, "smoke-ci-4242-1.json"), JSON.stringify({ passed: true, checks: { a: { ok: true } } }));
    const candidate = await runStep("Dev channel candidate", inputs, dir);
    expect(candidate.result.status).toBe(0);
    expect(JSON.parse(readFileSync(path.join(bake.out, "channel-dev.json"), "utf8")).bake).toBe("images/cmux-vm/bake.ts --agent-tools --dev-tree (CI run 4242)");
    // Both sides build the run's commit, and a dev tree snapshot is kept only when its first build passed (not skipped or cancelled).
    expect(workflowText).toContain('first-build.ts --mode before --snapshot "$snapshot" --tag "$TAG" --ref "$GITHUB_SHA"');
    expect(workflowText).toContain("steps.smoke.outcome == 'success' && (!inputs.dev_tree || steps.first_build.outcome == 'success') && (!(inputs.agent_tools && inputs.probes) || steps.agent_tools_probe.outcome == 'success') && '--keep-snapshot'");
  });

  test("no run script interpolates an expression (inputs reach scripts through env only)", () => {
    for (const s of job.steps) if (s.run) expect(s.run).not.toContain("${{");
  });

  test("a failed smoke exposes its concrete checks and artifact to the caller", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-bake-smoke-failure-"));
    dirs.push(dir);
    const inputs = { ...BASE };
    const out = path.join(dir, "cmux-vm-image-out");
    mkdirSync(out, { recursive: true });
    writeFileSync(path.join(out, "smoke-ci-4242-1.json"), JSON.stringify({
      error: "edge-rule phase after 12 s: no answer",
      passed: false,
      checks: {
        "edge-rule-resolve": { ok: false, detail: "resolve-public: no answer | resolve-api: no answer" },
        "daemon-listening": { ok: true, detail: "ok" },
      },
    }));
    const summary = await runStep("Summarize smoke failure", inputs, dir, "sh-test", { smokeOutcome: "failure" });
    expect(summary.result.status).toBe(0);
    const output = readFileSync(path.join(dir, "github-output"), "utf8");
    expect(output).toContain("details<<SMOKE_FAILURE_EOF");
    expect(output).toContain("Error: edge-rule phase after 12 s: no answer");
    expect(output).toContain("- edge-rule-resolve: resolve-public: no answer | resolve-api: no answer");
    expect(output).toContain("https://github.com/manaflow-ai/cmux/actions/runs/4242#artifacts");
  });

  test("bake.ts --team-vm selects the team image", () => {
    expect(bakeOptionsFromArgv(["bun", "bake.ts", "--tag", "t"]).teamVm).toBe(false);
    expect(bakeOptionsFromArgv(["bun", "bake.ts", "--tag", "t", "--team-vm"]).teamVm).toBe(true);
  });

  for (const teamVm of [false, true]) {
    test(`team_vm=${teamVm}: bake and smoke flags, names and the dev channel candidate`, async () => {
      const dir = mkdtempSync(path.join(tmpdir(), "cmux-bake-workflow-"));
      dirs.push(dir);
      const inputs = { ...BASE, team_vm: teamVm };

      const bake = await runStep("Bake", inputs, dir);
      expect(bake.result.status).toBe(0);
      const tag = teamVm ? "ci-team-4242-1" : "ci-4242-1";
      expect(bake.env.TAG).toBe(tag);
      expect(bake.argv.at(-1)).toBe(`../images/cmux-vm/bake.ts --tag ${tag} --out-dir ${bake.out} --agent-tools${teamVm ? " --team-vm" : ""}`);
      expect(readFileSync(path.join(dir, "github-output"), "utf8")).toContain("snapshot=sh-test");

      const smoke = await runStep("Smoke", inputs, dir);
      expect(smoke.result.status).toBe(0);
      expect(smoke.argv.at(-1)).toBe(`../images/cmux-vm/smoke.ts --snapshot sh-test --tag ${tag} --clones 2 --idle-seconds 120 --out-dir ${smoke.out} --edge-baseline none${teamVm ? " --team-vm" : ""}`);
      // An image roll judges the edge-rule clone against the live image (smoke.ts --edge-baseline live).
      const rollSmoke = await runStep("Smoke", { ...inputs, roll: true }, dir);
      expect(rollSmoke.argv.at(-1)).toContain(" --edge-baseline live");

      // What bake.ts and smoke.ts write into the out dir.
      const name = `cmuxnp-dev-vmimg-${tag}`;
      // The team image's bake recorded no inputs key (as a --dev-tree bake would not): its candidate carries none.
      writeFileSync(path.join(bake.out, `bake-${name}.json`), JSON.stringify({ name, lockSha256: "f".repeat(64), desktop: { role: "desktop", program: "cmux-rd", version: "0.2.3", socketUnit: "cmux-agent-rd.socket", socket: "/run/cmux-rd/desktop.sock" }, ...(teamVm ? { teamFilesRoot: "/srv/team root:cmux-ssh 2750" } : { inputsSha256: "e".repeat(64), disk: { schema: 1, source: "bake", root: { used_mib: 5324 } } }) }));
      const smokeReport = path.join(bake.out, `smoke-${tag}.json`);
      writeFileSync(smokeReport, JSON.stringify({ passed: false, checks: { a: { ok: false } } }));
      const refused = await runStep("Dev channel candidate", inputs, dir);
      expect(refused.result.status).not.toBe(0);

      writeFileSync(smokeReport, JSON.stringify({ passed: true, checks: { a: { ok: true }, b: { ok: true } } }));
      const candidate = await runStep("Dev channel candidate", inputs, dir);
      expect(candidate.result.status).toBe(0);
      const recorded = JSON.parse(readFileSync(path.join(bake.out, "channel-dev.json"), "utf8"));
      expect(recorded).toMatchObject({
        schema: 1,
        env: "dev",
        var: teamVm ? "TEAM_VM_SNAPSHOT" : "CLOUD_FREESTYLE_SNAPSHOT",
        snapshot: name,
        snapshot_id: "sh-test",
        source_sha: "abc123def456",
        run: 4242,
        desktop: { role: "desktop", program: "cmux-rd", version: "0.2.3", socketUnit: "cmux-agent-rd.socket", socket: "/run/cmux-rd/desktop.sock" },
        bake: `images/cmux-vm/bake.ts --agent-tools${teamVm ? " --team-vm" : ""} (CI run 4242)`,
        smoke: { result: "PASSED", detail: `smoke.ts --clones 2${teamVm ? " --team-vm" : ""} (CI run 4242): 2 checks passed` },
      });
      if (teamVm) expect(recorded.team_files_root).toBe("/srv/team root:cmux-ssh 2750");
      else expect(recorded).not.toHaveProperty("team_files_root");
      if (teamVm) expect(recorded).not.toHaveProperty("inputs_sha256");
      else expect(recorded.inputs_sha256).toBe("e".repeat(64));
      // The bake's disk record (disk-record.ts) rides into channels/dev.json history; a bake without one adds nothing.
      if (teamVm) expect(recorded).not.toHaveProperty("disk");
      else expect(recorded.disk).toEqual({ schema: 1, source: "bake", root: { used_mib: 5324 } });
    });
  }
});

describe("cloud-vm-image-bake.yml large_image", () => {
  const mkdir = () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-bake-large-"));
    dirs.push(dir);
    return dir;
  };
  const tag = "ci-4242-1";
  const name = `cmuxnp-dev-vmimg-${tag}`;
  const bakeRecord = { name, lockSha256: "f".repeat(64), inputsSha256: "e".repeat(64) };
  const largeRecord = { name: `${name}-large`, snapshotId: LARGE_SNAPSHOT, size: { vcpu: 4, memGiB: 16, diskGiB: 64 }, grow: { callMs: 400, guestViewMs: 1300 }, snapshotMs: 900, ms: 2500 };
  const candidateOf = (out: string) => JSON.parse(readFileSync(path.join(out, "channel-dev.json"), "utf8")) as Record<string, unknown>;
  test("is off by default for a dispatch and for the image roll's call", () => {
    expect(workflow.on.workflow_dispatch.inputs.large_image).toMatchObject({ type: "boolean", default: false });
    expect((workflow.on as unknown as { workflow_call: { inputs: Record<string, { default: unknown }> } }).workflow_call.inputs.large_image).toMatchObject({ default: false });
  });

  test("off: the bake gets no --large, and the large smoke does not run", async () => {
    const dir = mkdir();
    const bake = await runStep("Bake", BASE, dir);
    expect(bake.argv.at(-1)).toBe(`../images/cmux-vm/bake.ts --tag ${tag} --out-dir ${bake.out} --agent-tools`);
    expect(readFileSync(path.join(dir, "github-output"), "utf8")).toBe("snapshot=sh-test\nlarge_snapshot=\n");
    expect(bake.result.stdout).not.toContain("::warning");
    expect(job.steps.find((s) => s.name === "Large image smoke")!.if).toBe("inputs.mode == 'bake' && steps.bake.outputs.large_snapshot != ''");
  });

  test("on: the bake gets --large, the image's id is still IMAGE_ID's, and the large id has its own output", async () => {
    const dir = mkdir();
    const bake = await runStep("Bake", { ...BASE, large_image: true, layered: true }, dir);
    expect(bake.result.status).toBe(0);
    expect(bake.argv.at(-1)).toBe(`../images/cmux-vm/bake.ts --tag ${tag} --out-dir ${bake.out} --agent-tools --layered --defer-inventory --large`);
    expect(readFileSync(path.join(dir, "github-output"), "utf8")).toBe(`snapshot=sh-test\nlarge_snapshot=${LARGE_SNAPSHOT}\n`);
    const smoke = await runStep("Large image smoke", { ...BASE, large_image: true }, dir);
    expect(smoke.result.status).toBe(0);
    expect(smoke.argv.at(-1)).toBe(`../images/cmux-vm/large-smoke.ts --snapshot ${LARGE_SNAPSHOT} --tag ${tag} --clones 2 --out-dir ${smoke.out}`);
  });

  test("the large image never gates the run: its smoke step may fail, and a bake that made none only warns", () => {
    const large = job.steps.find((s) => s.name === "Large image smoke") as Step & { "continue-on-error"?: boolean };
    expect(large["continue-on-error"]).toBe(true);
    expect(step("Bake").run).toContain("::warning title=Large image::the bake made no large image");
    // The image's own smoke reads the image's id only.
    expect(step("Smoke").env!.SNAPSHOT).toBe("${{ steps.bake.outputs.snapshot }}");
  });

  test("the candidate records the large image only when its own smoke passed on that snapshot; nothing else changes", async () => {
    const dir = mkdir();
    const out = path.join(dir, "cmux-vm-image-out");
    mkdirSync(out, { recursive: true });
    const inputs = { ...BASE, large_image: true };
    const bakeJson = path.join(out, `bake-${name}.json`);
    const largeSmoke = path.join(out, `smoke-large-${tag}.json`);
    writeFileSync(path.join(out, `smoke-${tag}.json`), JSON.stringify({ passed: true, checks: { a: { ok: true } } }));

    // jq loads HOME/.jq for each invocation. Replay the second boundary that failed in CI without waiting.
    const before = "2026-11-21T23:15:13Z";
    const after = "2026-11-21T23:15:14Z";
    const setClock = (at: string) => writeFileSync(path.join(dir, ".jq"), `def now: "${at}" | fromdate;\n`);
    setClock(before);

    // Today's candidate: no large image baked.
    writeFileSync(bakeJson, JSON.stringify(bakeRecord));
    expect((await runStep("Dev channel candidate", inputs, dir)).result.status).toBe(0);
    const today = candidateOf(out);
    expect(today).toMatchObject({ baked_at: before, smoke: { at: before }, cmux_tui: { committed_at: before } });
    expect(today).not.toHaveProperty("large");

    // Baked and smoked one second later.
    setClock(after);
    // Compare both candidates at the same instant, including future timestamp fields.
    expect((await runStep("Dev channel candidate", inputs, dir)).result.status).toBe(0);
    const withoutLarge = candidateOf(out);
    expect(withoutLarge).not.toHaveProperty("large");
    writeFileSync(bakeJson, JSON.stringify({ ...bakeRecord, large: largeRecord }));
    writeFileSync(largeSmoke, JSON.stringify({ snapshotId: LARGE_SNAPSHOT, passed: true, checks: { a: { ok: true }, b: { ok: true }, c: { ok: true } } }));
    expect((await runStep("Dev channel candidate", inputs, dir)).result.status).toBe(0);
    const recorded = candidateOf(out);
    expect(recorded).toMatchObject({ baked_at: after, smoke: { at: after }, cmux_tui: { committed_at: after } });
    expect(recorded.large).toMatchObject({
      snapshot: `${name}-large`,
      snapshot_id: LARGE_SNAPSHOT,
      size: { vcpu: 4, mem_gib: 16, disk_gib: 64 },
      smoke: { result: "PASSED", at: after, detail: "large-smoke.ts (CI run 4242): 3 checks passed" },
    });
    expect(recorded).toEqual({ ...withoutLarge, large: recorded.large });
    expect(recorded.snapshot_id).toBe("sh-test");

    // A failed large smoke, a smoke of another snapshot, and no smoke at all: the candidate is today's.
    for (const report of [{ snapshotId: LARGE_SNAPSHOT, passed: false, checks: {} }, { snapshotId: `sh-${"b".repeat(32)}`, passed: true, checks: {} }]) {
      writeFileSync(largeSmoke, JSON.stringify(report));
      expect((await runStep("Dev channel candidate", inputs, dir)).result.status).toBe(0);
      expect(candidateOf(out)).not.toHaveProperty("large");
    }
    rmSync(largeSmoke);
    expect((await runStep("Dev channel candidate", inputs, dir)).result.status).toBe(0);
    expect(candidateOf(out)).not.toHaveProperty("large");
  });

  test("the large snapshot is kept only when the image's is kept and the candidate records it", async () => {
    const cleanups = async (candidate: Record<string, unknown> | undefined, smokePassed: boolean) => {
      const dir = mkdir();
      const out = path.join(dir, "cmux-vm-image-out");
      mkdirSync(path.join(out, "large"), { recursive: true });
      writeFileSync(path.join(out, "resources.tsv"), "");
      writeFileSync(path.join(out, "large", "resources.tsv"), "");
      if (candidate) writeFileSync(path.join(out, "channel-dev.json"), JSON.stringify(candidate));
      const r = await runStep("Delete everything this run created", { ...BASE, large_image: true }, dir, "sh-test", { smokePassed });
      expect(r.result.status).toBe(0);
      return r.argv.filter((a) => a.includes("cleanup.ts")).map((a) => a.replace(out, "OUT"));
    };
    const main = "../images/cmux-vm/cleanup.ts --ledger OUT/resources.tsv";
    const large = "../images/cmux-vm/cleanup.ts --ledger OUT/large/resources.tsv";
    const withLarge = { snapshot_id: "sh-test", large: { snapshot_id: LARGE_SNAPSHOT } };
    expect(await cleanups(withLarge, true)).toEqual([`${main} --keep-snapshot`, `${large} --keep-snapshot`]);
    // The image is kept, the large image's smoke failed (no `large` in the candidate): only the large one goes.
    expect(await cleanups({ snapshot_id: "sh-test" }, true)).toEqual([`${main} --keep-snapshot`, large]);
    // The image's own smoke failed: nothing is kept, whatever an earlier candidate file says.
    expect(await cleanups(withLarge, false)).toEqual([main, large]);
    expect(await cleanups(undefined, false)).toEqual([main, large]);
  });
});

describe("cloud-vm-image-bake.yml mode prod-copy", () => {
  const mkdir = () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-bake-workflow-"));
    dirs.push(dir);
    return dir;
  };
  const refusals: Array<[string, Partial<Inputs>, { key?: string; ref?: string; missing?: string }]> = [
    ["no production key", {}, { key: "" }],
    ["no test profile email", {}, { key: "s3cr3t-key", missing: "CMUX_UITEST_STACK_EMAIL" }],
    ["no test profile password", {}, { key: "s3cr3t-key", missing: "CMUX_UITEST_STACK_PASSWORD" }],
    ["a dispatch from another branch", {}, { key: "s3cr3t-key", ref: "refs/heads/main" }],
    ["a dev_snapshot that is not an id", { dev_snapshot: "cmuxnp-dev-vmimg-x" }, { key: "s3cr3t-key" }],
    ["probes (the dev API)", { probes: true }, { key: "s3cr3t-key" }],
    ["dev_tree", { dev_tree: true }, { key: "s3cr3t-key" }],
  ];
  for (const [label, over, extra] of refusals) {
    test(`refuses ${label} before checkout, creating nothing`, async () => {
      const dir = mkdir();
      const r = await runStep("Check the production copy inputs", { ...PROD_COPY, ...over }, dir, "sh-test", extra);
      expect(r.result.status).not.toBe(0);
      expect(r.result.stdout).toContain("::error title=Production copy::");
      expect(r.argv).toEqual([]);
    });
  }

  test("plans, checks the account, bakes with the dev image's flags, smokes, and writes channel-production.json", async () => {
    const dir = mkdir();
    expect((await runStep("Check the production copy inputs", PROD_COPY, dir, "sh-test", { key: "s3cr3t-key" })).result.status).toBe(0);
    const planned = await runStep("Plan the production copy", PROD_COPY, dir, "sh-test", { key: "s3cr3t-key", bunOut: "FLAGS --prod-copy --agent-tools --team-vm\\nVAR TEAM_VM_SNAPSHOT\\n" });
    expect(planned.result.status).toBe(0);
    expect(planned.argv).toEqual([`scripts/cmux-vm-image/prod-copy.ts plan --dev-snapshot ${PROD_COPY.dev_snapshot}`, "scripts/cmux-vm-image/prod-copy.ts account-check"]);
    // The account check uses trusted channel records; the key only reaches bun as a 0600 file,
    // never in bun's environment.
    expect(planned.env).not.toHaveProperty("FREESTYLE_PROD_ANCHOR");
    expect(readFileSync(path.join(dir, "bun.env"), "utf8")).toBe("key-in-env=0 file-mode=600\n");
    const outputs = readFileSync(path.join(dir, "github-output"), "utf8");
    expect(outputs).toBe("flags=--prod-copy --agent-tools --team-vm\nvar=TEAM_VM_SNAPSHOT\nteam_vm=--team-vm\n");
    const plan = { flags: "--prod-copy --agent-tools --team-vm", var: "TEAM_VM_SNAPSHOT", team_vm: "--team-vm" };

    const bake = await runStep("Bake the production copy", PROD_COPY, dir, "sh-prod", { key: "s3cr3t-key", plan });
    expect(bake.result.status).toBe(0);
    expect(bake.argv.at(-1)).toBe(`../images/cmux-vm/bake.ts --tag ci-4242-1 --out-dir ${bake.out} --prod-copy --agent-tools --team-vm`);
    const smoke = await runStep("Smoke the production copy", PROD_COPY, dir, "sh-prod", { key: "s3cr3t-key", plan });
    expect(smoke.argv.at(-1)).toBe(`../images/cmux-vm/smoke.ts --snapshot sh-prod --tag ci-4242-1 --clones 2 --out-dir ${smoke.out} --team-vm`);

    // account-check, bake and smoke each saw a 0600 key file and no key in their environment.
    expect(readFileSync(path.join(dir, "bun.env"), "utf8")).toBe("key-in-env=0 file-mode=600\n".repeat(3));
    const name = "cmuxnp-prod-vmimg-ci-4242-1";
    writeFileSync(path.join(bake.out, `bake-${name}.json`), JSON.stringify({ name, lockSha256: "f".repeat(64), desktop: { role: "desktop", program: "cmux-rd", version: "0.2.3", socketUnit: "cmux-agent-rd.socket", socket: "/run/cmux-rd/desktop.sock" }, teamFilesRoot: "/srv/team root:cmux-ssh 2750", inputsSha256: "e".repeat(64) }));
    writeFileSync(path.join(bake.out, "smoke-ci-4242-1.json"), JSON.stringify({ passed: true, checks: { a: { ok: true } } }));
    const candidate = await runStep("Production copy candidate", PROD_COPY, dir, "sh-prod", { key: "s3cr3t-key", plan });
    expect(candidate.result.status).toBe(0);
    expect(JSON.parse(readFileSync(path.join(bake.out, "channel-production.json"), "utf8"))).toMatchObject({
      schema: 1,
      env: "production",
      copy_of: PROD_COPY.dev_snapshot,
      var: "TEAM_VM_SNAPSHOT",
      snapshot: name,
      snapshot_id: "sh-prod",
      lock_sha256: "f".repeat(64),
      desktop: { role: "desktop", program: "cmux-rd", version: "0.2.3", socketUnit: "cmux-agent-rd.socket", socket: "/run/cmux-rd/desktop.sock" },
      run: 4242,
      bake: "images/cmux-vm/bake.ts --prod-copy --agent-tools --team-vm (CI run 4242)",
      smoke: { result: "PASSED", detail: "smoke.ts --clones 2 --team-vm (CI run 4242): 1 checks passed" },
      team_files_root: "/srv/team root:cmux-ssh 2750",
      inputs_sha256: "e".repeat(64),
    });

    // A dev-named bake is never written as a production candidate.
    rmSync(path.join(bake.out, `bake-${name}.json`));
    writeFileSync(path.join(bake.out, "bake-cmuxnp-dev-vmimg-ci-4242-1.json"), JSON.stringify({ name: "cmuxnp-dev-vmimg-ci-4242-1", lockSha256: "f".repeat(64) }));
    expect((await runStep("Production copy candidate", PROD_COPY, dir, "sh-prod", { key: "s3cr3t-key", plan })).result.status).not.toBe(0);
  });

  test("a plan with unexpected flags stops before the account check", async () => {
    const dir = mkdir();
    const r = await runStep("Plan the production copy", PROD_COPY, dir, "sh-test", { key: "s3cr3t-key", bunOut: "FLAGS --prod-copy --dev-tree\\nVAR CLOUD_FREESTYLE_SNAPSHOT\\n" });
    expect(r.result.status).not.toBe(0);
    expect(r.argv).toEqual([`scripts/cmux-vm-image/prod-copy.ts plan --dev-snapshot ${PROD_COPY.dev_snapshot}`]);
  });

  test("the copy is kept only once its candidate is written; dev keeping is unchanged", () => {
    const prod = job.steps.find((s) => s.name === "Delete everything this production copy run created")!;
    expect(prod.if).toBe("always() && inputs.mode == 'prod-copy'");
    expect(prod.env!.KEEP).toBe("${{ steps.prod_candidate.outcome == 'success' && '--keep-snapshot' || '' }}");
    expect(job.steps.find((s) => s.name === "Delete everything this run created")!.if).toBe("always() && inputs.mode != 'prod-copy'");
  });
});
