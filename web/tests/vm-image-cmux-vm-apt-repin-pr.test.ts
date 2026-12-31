import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { runChild } from "./helpers/run-child";

// images/cmux-vm/apt-repin-pr.sh: the one lock PR that moves every Ubuntu pin to one snapshot
// (.github/workflows/cloud-vm-apt-repin.yml). 2026-12-12: the base took gcc-14's security update and the lock's
// pins did not, so the graduated closure broke every bake until a person relocked it.
const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const script = path.join(REPO_ROOT, "images/cmux-vm/apt-repin-pr.sh");
const dirs: string[] = [];
afterAll(() => {
  for (const d of dirs) rmSync(d, { recursive: true, force: true });
});

const lockText = `${JSON.stringify({ apt: { ubuntu: { snapshot: "20261203T000000Z", graduated: ["libgfortran5=14.2.0-4ubuntu2~24.04.1"] } } }, null, 2)}\n`;

// Stands in for apt-debs.ts: --repin moves the one pin unless FAKE_NO_MOVE, --check fails when FAKE_CHECK_FAILS.
const fakeAptDebs = `
import { readFileSync, writeFileSync, appendFileSync } from "node:fs";
const argv = process.argv;
const lock = argv[argv.indexOf("--lock") + 1];
appendFileSync(process.env.FAKE_LOG, argv.slice(2).join(" ") + "\\n");
if (argv.includes("--check")) process.exit(process.env.FAKE_CHECK_FAILS ? 1 : 0);
const j = JSON.parse(readFileSync(lock, "utf8"));
j.apt.ubuntu.snapshot = argv[argv.indexOf("--snapshot") + 1];
if (!process.env.FAKE_NO_MOVE) {
  j.apt.ubuntu.graduated = ["libgfortran5=14.2.0-4ubuntu2~24.04.2"];
  console.log("repin: libgfortran5 14.2.0-4ubuntu2~24.04.1 -> 14.2.0-4ubuntu2~24.04.2");
}
writeFileSync(lock, JSON.stringify(j, null, 2) + "\\n");
`;

describe("images/cmux-vm/apt-repin-pr.sh", () => {
  const git = async (cwd: string, ...args: string[]) => {
    const r = await runChild("git", ["-c", "user.name=t", "-c", "user.email=t@invalid", "-c", "init.defaultBranch=main", ...args], { cwd });
    if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr}`);
    return r.stdout.trim();
  };

  async function setup() {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-apt-repin-pr-"));
    dirs.push(dir);
    const seed = path.join(dir, "seed");
    mkdirSync(path.join(seed, "images/cmux-vm"), { recursive: true });
    writeFileSync(path.join(seed, "images/cmux-vm/inputs.lock.json"), lockText);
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
      `#!/usr/bin/env bash\necho "$*" >> "${dir}/gh.log"\nprev=\nfor a in "$@"; do [ "$prev" = --body-file ] && cat "$a" >> "${dir}/gh.log"; prev="$a"; done\ncase "$1 $2" in\n  "pr list") cat "${dir}/head_pr" 2>/dev/null ;;\n  "pr create") echo "https://github.com/manaflow-ai/cmux/pull/900" ;;\nesac\nexit 0\n`,
    );
    chmodSync(gh, 0o755);
    writeFileSync(path.join(dir, "apt-debs.ts"), fakeAptDebs);
    const read = (f: string) => (existsSync(path.join(dir, f)) ? readFileSync(path.join(dir, f), "utf8") : "");
    return { dir, co: path.join(dir, "co"), origin: path.join(dir, "origin.git"), ghLog: () => read("gh.log"), fakeLog: () => read("fake.log") };
  }
  const run = (s: Awaited<ReturnType<typeof setup>>, env: Record<string, string> = {}) =>
    runChild("bash", [script], {
      cwd: s.co,
      env: {
        HOME: s.dir,
        PATH: `${path.join(s.dir, "bin")}:${process.env.PATH}`,
        REPIN_NO_AUTH: "1",
        REPIN_APT_DEBS: path.join(s.dir, "apt-debs.ts"),
        REPIN_SNAPSHOT: "20261212T000000Z",
        REPIN_RUN_URL: "https://example.invalid/run/1",
        FAKE_LOG: path.join(s.dir, "fake.log"),
        GITHUB_OUTPUT: path.join(s.dir, "out"),
        ...env,
      },
    });

  test("a moved pin: repins to the one snapshot, checks it, pushes one branch with only the lock changed and opens one PR naming the move", async () => {
    const s = await setup();
    const r = await run(s);
    expect({ status: r.status, stderr: r.status === 0 ? "" : r.stderr }).toEqual({ status: 0, stderr: "" });
    expect(r.stdout.trim().split("\n").at(-1)).toBe("pr-opened https://github.com/manaflow-ai/cmux/pull/900");
    expect(s.fakeLog().trim().split("\n").map((l) => l.replace(/--lock \S+ /, ""))).toEqual(["--repin --snapshot 20261212T000000Z", "--check"]);
    expect(await git(s.origin, "diff", "--name-only", "feat-cmux-next", "image-lock/apt-repin")).toBe("images/cmux-vm/inputs.lock.json");
    const pushed = JSON.parse(await git(s.origin, "show", "image-lock/apt-repin:images/cmux-vm/inputs.lock.json"));
    expect(pushed.apt.ubuntu).toEqual({ snapshot: "20261212T000000Z", graduated: ["libgfortran5=14.2.0-4ubuntu2~24.04.2"] });
    expect(s.ghLog()).toContain("pr create");
    expect(s.ghLog()).toContain("- libgfortran5 14.2.0-4ubuntu2~24.04.1 -> 14.2.0-4ubuntu2~24.04.2");
    expect(s.ghLog()).toContain("## Changelog");
  });

  test("an open PR from the branch is updated, never duplicated", async () => {
    const s = await setup();
    writeFileSync(path.join(s.dir, "head_pr"), "https://github.com/manaflow-ai/cmux/pull/901\n");
    const r = await run(s);
    expect(r.status).toBe(0);
    expect(r.stdout.trim().split("\n").at(-1)).toBe("pr-updated https://github.com/manaflow-ai/cmux/pull/901");
    expect(s.ghLog()).not.toContain("pr create");
  });

  test("no pin moved: the snapshot date alone opens nothing and pushes nothing", async () => {
    const s = await setup();
    const r = await run(s, { FAKE_NO_MOVE: "1" });
    expect(r.status).toBe(0);
    expect(r.stdout.trim().split("\n").at(-1)).toBe("nothing no pin moved between 20261203T000000Z and 20261212T000000Z");
    expect(s.ghLog()).toBe("");
    expect(await git(s.origin, "branch", "--list", "image-lock/apt-repin")).toBe("");
  });

  test("a pin that does not resolve in the snapshot fails the run before anything is pushed", async () => {
    const s = await setup();
    const r = await run(s, { FAKE_CHECK_FAILS: "1" });
    expect(r.status).not.toBe(0);
    expect(s.ghLog()).toBe("");
    expect(await git(s.origin, "branch", "--list", "image-lock/apt-repin")).toBe("");
  });

  test("a malformed snapshot is refused", async () => {
    const s = await setup();
    const r = await run(s, { REPIN_SNAPSHOT: "2026-12-12" });
    expect(r.status).toBe(2);
    expect(s.fakeLog()).toBe("");
  });

  test("the workflow runs the script on feat-cmux-next with the lock PR App key, one at a time", () => {
    const wf = readFileSync(path.join(REPO_ROOT, ".github/workflows/cloud-vm-apt-repin.yml"), "utf8");
    expect(wf).toContain("bash images/cmux-vm/apt-repin-pr.sh");
    expect(wf).toContain("github.ref == 'refs/heads/feat-cmux-next'");
    expect(wf).toContain("environment: cmux-vm-production");
    expect(wf).toContain("group: cloud-vm-apt-repin");
    expect(wf).toContain("timeout-minutes:");
  });
});
