import { afterAll, describe, expect } from "bun:test";
import { concurrentTest as test } from "./helpers/concurrent-test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { DEFAULT_LOCK_PATH, parseInputsLock, withBaseObservation, withFingerprint } from "../scripts/cmux-vm-image/lock";
import { decideRelock, parseObservation } from "../scripts/cmux-vm-image/relock";
import { runChild } from "./helpers/run-child";

// The base image's package list drifts; the bake workflow re-measures it on two boots and a lock PR records it
// (relock.ts, images/cmux-vm/relock-pr.sh), instead of a hand PR each time (cmux#77636).

const lockText = readFileSync(DEFAULT_LOCK_PATH, "utf8");
const lock = parseInputsLock(lockText).base;
const fp = lock.fingerprint;
const SHA_A = "a".repeat(64);
const SHA_B = "b".repeat(64);
const same = { kernelRelease: fp.kernelRelease, dpkgListSha256: fp.dpkgListSha256, dpkgPackageCount: fp.dpkgPackageCount };
const drifted = { kernelRelease: fp.kernelRelease, dpkgListSha256: SHA_A, dpkgPackageCount: fp.dpkgPackageCount + 1 };
const closureDrifted = {
  ...drifted,
  basePackages: { ...lock.basePackages, tmux: "3.4-1ubuntu0.4" },
  runtimes: { ...lock.runtimes, node: "v26.16.0" },
};

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const dirs: string[] = [];
afterAll(() => {
  for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
});

describe("decideRelock", () => {
  test("a match costs one boot: the second measurement is never taken", async () => {
    const decision = await decideRelock(lockText, same, async () => {
      throw new Error("second boot must not run");
    });
    expect(decision).toEqual({ action: "match" });
  });

  test("a drift that two boots agree on is recorded", async () => {
    const decision = await decideRelock(lockText, drifted, async () => ({ ...drifted }));
    expect(decision.action).toBe("relock");
    if (decision.action === "relock") {
      expect(decision.observed).toEqual(drifted);
      expect(decision.problems.join("\n")).toContain(SHA_A);
    }
  });

  test("a list that differs between the two boots is not recorded", async () => {
    const decision = await decideRelock(lockText, drifted, async () => ({ ...drifted, dpkgListSha256: SHA_B }));
    expect(decision.action).toBe("unstable");
  });

  test("a kernel-only drift is a drift too", async () => {
    const kernel = { ...same, kernelRelease: "9.9.9" };
    expect((await decideRelock(lockText, kernel, async () => kernel)).action).toBe("relock");
  });

  test("a stable package and runtime closure drift is recorded", async () => {
    const decision = await decideRelock(lockText, closureDrifted, async () => ({ ...closureDrifted }));
    expect(decision.action).toBe("relock");
    if (decision.action === "relock") {
      expect(decision.problems).toEqual(expect.arrayContaining([
        "base package tmux: lock 3.4-1ubuntu0.3, base 3.4-1ubuntu0.4",
        "base runtime node: lock v26.15.0, base v26.16.0",
      ]));
    }
  });

  test("parseObservation reads the bake's fingerprint output and refuses anything else", () => {
    expect(parseObservation(`6.1.102\n${SHA_A}\n 419\n`)).toEqual({ kernelRelease: "6.1.102", dpkgListSha256: SHA_A, dpkgPackageCount: 419 });
    expect(() => parseObservation("garbage")).toThrow();
    expect(() => parseObservation(`6.1\n${SHA_A.slice(1)}\n4`)).toThrow();
  });
});

describe("relock.ts apply", () => {
  test("writes exactly what bake.ts --update-lock writes (withFingerprint), and touches nothing else", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-relock-apply-"));
    dirs.push(dir);
    const file = path.join(dir, "inputs.lock.json");
    writeFileSync(file, lockText);
    const r = await runChild("bun", [path.join(REPO_ROOT, "web/scripts/cmux-vm-image/relock.ts"), "apply", "--kernel", "6.1.200", "--sha", SHA_A, "--count", "420", "--lock", file], { cwd: dir });
    expect(r.status).toBe(0);
    const written = readFileSync(file, "utf8");
    const recordedAt = JSON.parse(written).base.fingerprint.recordedAt as string;
    expect(written).toBe(withFingerprint(lockText, { kernelRelease: "6.1.200", dpkgListSha256: SHA_A, dpkgPackageCount: 420 }, recordedAt));
    const before = JSON.parse(lockText);
    const after = JSON.parse(written);
    delete before.base.fingerprint;
    delete after.base.fingerprint;
    expect(after).toEqual(before);
  });

  test("updates package and runtime closure fields when their fingerprint is unchanged", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-relock-closure-"));
    dirs.push(dir);
    const file = path.join(dir, "inputs.lock.json");
    writeFileSync(file, lockText);
    const r = await runChild("bun", [
      path.join(REPO_ROOT, "web/scripts/cmux-vm-image/relock.ts"), "apply",
      "--kernel", fp.kernelRelease, "--sha", fp.dpkgListSha256, "--count", String(fp.dpkgPackageCount),
      "--base-packages-json", JSON.stringify(closureDrifted.basePackages),
      "--runtimes-json", JSON.stringify(closureDrifted.runtimes), "--lock", file,
    ], { cwd: dir });
    expect(r.status).toBe(0);
    const written = JSON.parse(readFileSync(file, "utf8"));
    expect(written.base.basePackages.tmux).toBe("3.4-1ubuntu0.4");
    expect(written.base.runtimes.node).toBe("v26.16.0");
    expect(written.base.fingerprint).toMatchObject({
      kernelRelease: fp.kernelRelease,
      dpkgListSha256: fp.dpkgListSha256,
      dpkgPackageCount: fp.dpkgPackageCount,
    });
  });
});

describe("withFingerprint keeps the lock's own formatting", () => {
  test("only the four fingerprint lines change, so a relock PR's body stays small", () => {
    const written = withFingerprint(lockText, { kernelRelease: "6.1.200", dpkgListSha256: SHA_A, dpkgPackageCount: 420 }, "2026-12-09T00:00:00Z");
    const before = lockText.split("\n");
    const after = written.split("\n");
    expect(after.length).toBe(before.length);
    expect(after.filter((line, i) => line !== before[i]).length).toBeLessThanOrEqual(4);
    expect(JSON.parse(written).base.fingerprint).toEqual({ kernelRelease: "6.1.200", dpkgListSha256: SHA_A, dpkgPackageCount: 420, recordedAt: "2026-12-09T00:00:00Z" });
  });

  test("withBaseObservation changes only the measured closure blocks", () => {
    const written = withBaseObservation(lockText, closureDrifted, "2026-12-09T00:00:00Z");
    const parsed = JSON.parse(written);
    expect(parsed.base.basePackages.tmux).toBe("3.4-1ubuntu0.4");
    expect(parsed.base.runtimes.node).toBe("v26.16.0");
    expect(parsed.base.npmGlobals).toEqual(lock.npmGlobals);
    expect(written.split("\n").length).toBe(lockText.split("\n").length);
  });
});

describe("images/cmux-vm/relock-pr.sh", () => {
  const script = path.join(REPO_ROOT, "images/cmux-vm/relock-pr.sh");
  const git = async (cwd: string, ...args: string[]) => {
    const r = await runChild("git", ["-c", "user.name=t", "-c", "user.email=t@invalid", "-c", "init.defaultBranch=main", ...args], { cwd });
    if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr}`);
    return r.stdout.trim();
  };

  /** A bare origin whose feat-cmux-next holds the lock, a checkout of it, and a stub gh fed by files in `dir`. */
  async function setup(tipLock = lockText) {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-relock-pr-"));
    dirs.push(dir);
    const seed = path.join(dir, "seed");
    mkdirSync(path.join(seed, "images/cmux-vm"), { recursive: true });
    writeFileSync(path.join(seed, "images/cmux-vm/inputs.lock.json"), tipLock);
    await git(dir, "init", "-q", "seed");
    await git(seed, "checkout", "-q", "-b", "feat-cmux-next");
    await git(seed, "add", "-A");
    await git(seed, "commit", "-q", "-m", "tip");
    await git(dir, "clone", "-q", "--bare", "seed", "origin.git");
    await git(dir, "clone", "-q", "origin.git", "co");
    const bin = path.join(dir, "bin");
    mkdirSync(bin);
    const gh = path.join(bin, "gh");
    writeFileSync(
      gh,
      `#!/usr/bin/env bash\necho "$*" >> "${dir}/gh.log"\nprev=\nfor a in "$@"; do [ "$prev" = --body-file ] && cat "$a" >> "${dir}/gh.log"; prev="$a"; done\ncase "$1 $2" in\n  "pr list") if [[ " $* " == *" --head "* ]]; then cat "${dir}/head_pr" 2>/dev/null; else cat "${dir}/others" 2>/dev/null; fi ;;\n  "pr diff") cat "${dir}/other_diff" 2>/dev/null ;;\n  "pr create") echo "https://github.com/manaflow-ai/cmux/pull/900" ;;\nesac\nexit 0\n`,
    );
    chmodSync(gh, 0o755);
    return { dir, co: path.join(dir, "co"), origin: path.join(dir, "origin.git"), ghLog: () => (existsSync(path.join(dir, "gh.log")) ? readFileSync(path.join(dir, "gh.log"), "utf8") : "") };
  }
  const run = (s: Awaited<ReturnType<typeof setup>>, sha = SHA_A) =>
    runChild("bash", [script], {
      cwd: s.co,
      env: { HOME: s.dir, PATH: `${path.join(s.dir, "bin")}:${process.env.PATH}`, RELOCK_NO_AUTH: "1", RELOCK_TS: path.join(REPO_ROOT, "web/scripts/cmux-vm-image/relock.ts"), RELOCK_KERNEL: "6.1.102", RELOCK_SHA: sha, RELOCK_COUNT: "420", RELOCK_BASE_PACKAGES: JSON.stringify(closureDrifted.basePackages), RELOCK_RUNTIMES: JSON.stringify(closureDrifted.runtimes), RELOCK_RUN_URL: "https://example.invalid/run/1", GITHUB_OUTPUT: path.join(s.dir, "out") },
    });

  test("drift: pushes one branch from the tip with only the lock changed, and opens one PR whose body is the lock diff", async () => {
    const s = await setup();
    const r = await run(s);
    expect(r.status).toBe(0);
    expect(r.stdout.trim().split("\n").at(-1)).toBe("pr-opened https://github.com/manaflow-ai/cmux/pull/900");
    const changed = await git(s.origin, "diff", "--name-only", "feat-cmux-next", "image-lock/base-fingerprint");
    expect(changed).toBe("images/cmux-vm/inputs.lock.json");
    const pushed = JSON.parse(await git(s.origin, "show", "image-lock/base-fingerprint:images/cmux-vm/inputs.lock.json"));
    expect(pushed.base.fingerprint).toMatchObject({ dpkgListSha256: SHA_A, dpkgPackageCount: 420, kernelRelease: "6.1.102" });
    const log = s.ghLog();
    expect(log).toContain("pr create");
    expect(log).toContain(`+      "dpkgListSha256": "${SHA_A}"`);
    expect(log).toContain(fp.dpkgListSha256);
  });

  test("an open PR from the branch is updated, never duplicated", async () => {
    const s = await setup();
    writeFileSync(path.join(s.dir, "head_pr"), "https://github.com/manaflow-ai/cmux/pull/901\n");
    const r = await run(s, SHA_B);
    expect(r.status).toBe(0);
    expect(r.stdout.trim().split("\n").at(-1)).toBe("pr-updated https://github.com/manaflow-ai/cmux/pull/901");
    expect(s.ghLog()).not.toContain("pr create");
    expect(s.ghLog()).toContain("pr edit https://github.com/manaflow-ai/cmux/pull/901");
  });

  test("the same list measured again while its PR is open leaves the branch alone", async () => {
    const s = await setup();
    expect((await run(s)).status).toBe(0);
    const head = await git(s.origin, "rev-parse", "image-lock/base-fingerprint");
    writeFileSync(path.join(s.dir, "head_pr"), "https://github.com/manaflow-ai/cmux/pull/900\n");
    const r = await run(s);
    expect(r.stdout.trim().split("\n").at(-1)).toContain("nothing");
    expect(await git(s.origin, "rev-parse", "image-lock/base-fingerprint")).toBe(head);
  });

  test("another open PR (a hand one) that proposes the same list: no branch, no second PR", async () => {
    const s = await setup();
    writeFileSync(path.join(s.dir, "others"), "77636\n");
    writeFileSync(path.join(s.dir, "other_diff"), `+      "dpkgListSha256": "${SHA_A}",\n`);
    const r = await run(s);
    expect(r.status).toBe(0);
    expect(r.stdout.trim().split("\n").at(-1)).toBe(`nothing #77636 already proposes ${SHA_A}`);
    expect(s.ghLog()).not.toContain("pr create");
    expect((await runChild("git", ["rev-parse", "--verify", "image-lock/base-fingerprint"], { cwd: s.origin })).status).not.toBe(0);
  });

  test("the tip already records the list: nothing opens, and a stale open PR is closed", async () => {
    const s = await setup(withBaseObservation(withFingerprint(lockText, { kernelRelease: "6.1.102", dpkgListSha256: SHA_A, dpkgPackageCount: 420 }, "2026-12-08T00:00:00Z"), closureDrifted, "2026-12-08T00:00:00Z"));
    writeFileSync(path.join(s.dir, "head_pr"), "https://github.com/manaflow-ai/cmux/pull/901\n");
    const r = await run(s);
    expect(r.status).toBe(0);
    expect(r.stdout.trim().split("\n").at(-1)).toContain("nothing");
    expect(s.ghLog()).toContain("pr close https://github.com/manaflow-ai/cmux/pull/901");
    expect(s.ghLog()).not.toContain("pr create");
  });

  test("a malformed measurement is refused before anything is pushed", async () => {
    const s = await setup();
    const r = await run(s, "nothex");
    expect(r.status).toBe(2);
  });
});

describe("bake workflow wiring", () => {
  const wf = readFileSync(path.join(REPO_ROOT, ".github/workflows/cloud-vm-image-bake.yml"), "utf8");
  const roll = readFileSync(path.join(REPO_ROOT, ".github/workflows/cloud-vm-image-roll.yml"), "utf8");
  test("the measure step runs before the bake, on a roll only", () => {
    const measure = wf.indexOf("id: relock");
    expect(measure).toBeGreaterThan(0);
    expect(measure).toBeLessThan(wf.indexOf("id: bake\n"));
    expect(wf.slice(measure - 200, measure)).toContain("inputs.roll");
  });
  test("the lock PR job is gated on a measured drift, shares one concurrency group, and holds the App key in the production environment", () => {
    const job = wf.slice(wf.indexOf("  relock-pr:"), wf.indexOf("  first-build-before:"));
    expect(job).toContain("needs.bake.outputs.relock == 'true'");
    expect(job).toContain("group: cloud-vm-image-relock-pr");
    expect(job).toContain("environment: cmux-vm-production");
    expect(job).toContain("bash images/cmux-vm/relock-pr.sh");
    expect(wf).toContain("relock_base_packages: ${{ steps.relock.outputs.relock_base_packages }}");
    expect(wf).toContain("relock_runtimes: ${{ steps.relock.outputs.relock_runtimes }}");
    expect(job).toContain("RELOCK_BASE_PACKAGES: ${{ needs.bake.outputs.relock_base_packages }}");
    expect(job).toContain("RELOCK_RUNTIMES: ${{ needs.bake.outputs.relock_runtimes }}");
  });
  test("the roll passes the App secrets the lock PR job reads", () => {
    expect(wf).toContain("CMUX_PR_AUTOFIX_APP_KEY: { required: false }");
    expect(roll).toContain("CMUX_PR_AUTOFIX_APP_KEY: ${{ secrets.CMUX_PR_AUTOFIX_APP_KEY }}");
  });
});
