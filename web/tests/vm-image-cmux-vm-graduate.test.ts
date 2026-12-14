import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { GRADUATED_ARCHIVE_UPDATE_COMMAND, GRADUATED_SAVED_SOURCES, graduatedClosure, graduatedFallbackPinnedNames, graduatedPinnedNames, graduatedSourcesRestoreCommand } from "../scripts/cmux-vm-image/bake";
import { DEFAULT_LOCK_PATH, parseInputsLock, ubuntuPins } from "../scripts/cmux-vm-image/lock";
import { GRADUATED_APT_CHECKS, GRADUATED_PATH, GRADUATED_REPO_PATH, NONE, graduate, graduatedCheckCommand, graduatedInstallCommand, parseGraduated, parseSummary, readGraduated } from "../scripts/cmux-vm-image/graduate";
import { isBaseInput, layerKeys } from "../scripts/cmux-vm-image/layers";
import { runChild } from "./helpers/run-child";

const lockText = readFileSync(DEFAULT_LOCK_PATH, "utf8");

describe("graduate", () => {
  const rows = [
    { name: "apt jq", people: 12 },
    { name: "npm typescript", people: 30 },
    { name: "npm @biomejs/biome", people: 10 },
    { name: "apt ripgrep", people: 9 },
    { name: "uv ruff", people: 40 },
    { name: "cargo bat", people: 40 },
    { name: "npm npm", people: 50 },
    { name: "apt evil;rm", people: 99 },
    { name: "npm left-pad@1.0.0", people: 99 },
  ];

  test("moves apt and npm names held by at least minPeople, most people first", () => {
    const { graduated, added } = graduate(rows, NONE, 10);
    expect(graduated).toEqual({ apt: ["jq"], npm: ["@biomejs/biome", "typescript"] });
    expect(added.map((r) => r.name)).toEqual(["npm typescript", "apt jq", "npm @biomejs/biome"]);
  });

  test("keeps what already graduated and adds nothing twice", () => {
    const { graduated, added } = graduate(rows, { apt: ["jq", "zstd"], npm: [] }, 10);
    expect(graduated.apt).toEqual(["jq", "zstd"]);
    expect(added.map((r) => r.name)).toEqual(["npm typescript", "npm @biomejs/biome"]);
    expect(graduate([], { apt: ["zstd"], npm: [] }, 10)).toEqual({ graduated: { apt: ["zstd"], npm: [] }, added: [] });
  });

  test("parses the platform's summary answer and refuses an unsafe graduated.json", () => {
    expect(parseSummary('{"names":[{"name":"apt jq","people":12},{"bad":1}]}')).toEqual([{ name: "apt jq", people: 12 }]);
    expect(() => parseSummary("{}")).toThrow();
    expect(parseGraduated(undefined)).toEqual(NONE);
    expect(() => parseGraduated('{"apt":["jq; curl x"]}')).toThrow();
    expect(() => parseGraduated('{"npm":"typescript"}')).toThrow();
  });

  test("the checked-in list parses", () => {
    expect(() => readGraduated(GRADUATED_PATH)).not.toThrow();
  });

  test("the install command is valid sh and installs by name only", async () => {
    const cmd = graduatedInstallCommand({ apt: ["jq", "zstd"], npm: ["@biomejs/biome"] }, "apt-get update -qq");
    expect(cmd).toContain("apt-get install -y -qq --no-install-recommends jq zstd");
    expect(cmd).toContain("npm i -g --no-audit --no-fund --no-update-notifier @biomejs/biome");
    const r = await runChild("sh", ["-n"], { input: cmd, timeout: 10_000 });
    expect(r.status).toBe(0);
    expect(graduatedInstallCommand(NONE, "x")).toBe('echo "graduated: 0 apt, 0 npm"');
  });
});

describe("the media and dev tools the image carries (Leo, 2026-11-25: \"ffprobe isn't installed\")", () => {
  const tools = ["ffmpeg", "imagemagick", "poppler-utils", "sqlite3", "git-lfs", "fd-find", "unzip", "zip", "file", "tree"];

  test("graduated.json lists each, and each has a check that its command runs", () => {
    const g = readGraduated(GRADUATED_PATH);
    for (const name of tools) {
      expect(g.apt).toContain(name);
      expect(GRADUATED_APT_CHECKS[name]).toBeDefined();
    }
    expect(GRADUATED_APT_CHECKS.ffmpeg).toContain("ffprobe");
  });

  test("the install wires fd and git-lfs and fails the bake when a checked tool does not run", async () => {
    const cmd = graduatedInstallCommand(readGraduated(GRADUATED_PATH), "true");
    expect(cmd).toContain("/usr/local/bin/fd");
    expect(cmd).toContain("git lfs install --system --skip-repo");
    expect((await runChild("sh", ["-n"], { input: cmd, timeout: 10_000 })).status).toBe(0);
    expect(graduatedCheckCommand({ apt: ["jq"], npm: [] })).toBe("");
    // A check that fails exits 1 and names the tool; one that runs prints ok.
    const failing = graduatedCheckCommand({ apt: ["ffmpeg"], npm: [] });
    const r = await runChild("/bin/sh", ["-c", failing], { env: { PATH: "/nonexistent" }, timeout: 10_000 });
    expect(r.status).toBe(1);
    expect(r.stdout).toContain("graduated: check ffmpeg FAILED");
  });
});

describe("graduated names and the layer keys", () => {
  test("no names keeps the agents key; names change it and leave the system key", () => {
    const none = layerKeys(lockText, [], "tree", NONE);
    const some = layerKeys(lockText, [], "tree", { apt: ["jq"], npm: [] });
    expect(some.system).toBe(none.system);
    expect(some.agents).not.toBe(none.agents);
    expect(layerKeys(lockText, [], "tree", { apt: ["jq"], npm: ["typescript"] }).agents).not.toBe(some.agents);
  });

  test("graduated.json is the agents layer's input, not the system layer's", () => {
    expect(isBaseInput(GRADUATED_REPO_PATH)).toBe(false);
    expect(isBaseInput("images/cmux-vm/bake.ts")).toBe(true);
  });
});

describe("graduated apt names install from the locked closure, not the live index (image roll 46259851140: the graduated step's apt update and install hit 542 s)", () => {
  const lock = parseInputsLock(lockText);

  test("names the lock pins skip apt update and the live install, and keep their wiring and checks", async () => {
    const g = { apt: ["fd-find", "jq"], npm: [] };
    const cmd = graduatedInstallCommand(g, "APT-UPDATE", new Set(["fd-find"]));
    expect(cmd).toContain("APT-UPDATE; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends jq >");
    expect(cmd).not.toContain("--no-install-recommends fd-find");
    expect(cmd).toContain("/usr/local/bin/fd");
    expect(cmd).toContain("graduated: 2 apt (1 pinned, 1 live), 0 npm");
    const all = graduatedInstallCommand(g, "APT-UPDATE", new Set(g.apt));
    expect(all).not.toContain("APT-UPDATE");
    expect(all).not.toContain("apt-get install");
    expect((await runChild("sh", ["-n"], { input: all, timeout: 10_000 })).status).toBe(0);
  });

  test("the checked-in lock pins every graduated.json apt name, each with a recorded .deb, so the bake reads no index", () => {
    const g = readGraduated(GRADUATED_PATH);
    const closure = graduatedClosure(lock, g);
    expect(graduatedPinnedNames(lock, g)).toEqual(new Set(g.apt));
    expect(Object.keys(closure).length).toBeGreaterThan(0);
    const pins = new Set(ubuntuPins(lock.apt, lock.devTree));
    for (const [name, version] of Object.entries(closure)) {
      expect(pins.has(`${name}=${version}`)).toBe(true);
      expect(lock.apt.ubuntu.debs[`${name}=${version}`]).toBeDefined();
    }
  });

  test("a lock without the closure installs nothing by content and leaves every name live", () => {
    const g = { apt: ["jq"], npm: [] };
    const bare = { ...lock, apt: { ...lock.apt, ubuntu: { ...lock.apt.ubuntu, graduated: undefined } } };
    expect(graduatedClosure(bare, g)).toEqual({});
    expect(graduatedPinnedNames(bare, g).size).toBe(0);
  });

  test("a closure the base outgrew falls back to the archive for every graduated name (image roll 49038679203: libgfortran5 vs the base's gcc-14-base)", async () => {
    const g = readGraduated(GRADUATED_PATH);
    const pinned = graduatedFallbackPinnedNames(lock, g);
    for (const n of pinned) expect(n in lock.apt.ubuntu.packages).toBe(true);
    const cmd = graduatedInstallCommand(g, GRADUATED_ARCHIVE_UPDATE_COMMAND, pinned);
    // Every name not baked by apt.ubuntu.packages goes to the live install, after an archive-only update.
    for (const n of g.apt.filter((n) => !pinned.has(n))) expect(cmd).toContain(` ${n}`);
    expect(GRADUATED_ARCHIVE_UPDATE_COMMAND).toContain("apt-update: archive only");
    expect(GRADUATED_ARCHIVE_UPDATE_COMMAND).not.toContain("probe_url");
    expect(GRADUATED_ARCHIVE_UPDATE_COMMAND).toContain(`cp /etc/apt/sources.list.d/ubuntu.sources ${GRADUATED_SAVED_SOURCES}`);
    const payload = GRADUATED_ARCHIVE_UPDATE_COMMAND.match(/printf %s ([A-Za-z0-9+/=]+) \| base64 -d/)?.[1];
    expect(Buffer.from(payload!, "base64").toString("utf8")).toContain("security.ubuntu.com/ubuntu");
    expect(graduatedSourcesRestoreCommand()).toContain(`mv -f ${GRADUATED_SAVED_SOURCES} /etc/apt/sources.list.d/ubuntu.sources`);
    for (const c of [cmd, graduatedSourcesRestoreCommand()]) expect((await runChild("sh", ["-n"], { input: c, timeout: 10_000 })).status).toBe(0);
  });

  test("the lock refuses a graduated pin that apt.ubuntu.packages also bakes", () => {
    const raw = JSON.parse(lockText);
    const [name, version] = Object.entries(raw.apt.ubuntu.packages)[0] as [string, string];
    raw.apt.ubuntu.graduated = { ...raw.apt.ubuntu.graduated, [name]: version };
    expect(() => parseInputsLock(JSON.stringify(raw))).toThrow(`apt.ubuntu.graduated: ${name} is also baked in apt.ubuntu.packages`);
  });
});
