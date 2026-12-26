// The Harnesses page's Install (cx-uj5g8) runs a harness's install command in the user's login
// shell. A Mac without Node has no npm: Install uses the vendor's own installer there, and npm
// wherever it is, so an existing npm setup keeps its channel. Each command runs here under `sh`
// with stub programs that record what ran.
import { afterEach, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { INSTALL_COMMANDS } from "../src/agent-session/acpmux/harnesses/harnessRows";

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

/// Runs `command` with only stub programs on PATH (`npm` too when `withNpm`); each stub appends
/// its name, arguments and the env it cares about to a log. `curl` prints a script, the pipe's
/// reader (`bash` or `sh`) records it.
/// `drops`: the first download fails with curl's "could not resolve host" while the network is
/// down, and the network check (`curl -o /dev/null`) fails that many times before it answers.
function run(
  command: string,
  withNpm: boolean,
  curlExit = 0,
  drops = 0,
  broken = false,
): { code: number; log: string[] } {
  const dir = mkdtempSync(join(tmpdir(), "harness-install-"));
  dirs.push(dir);
  const log = join(dir, "log");
  writeFileSync(log, "");
  const stub = (name: string, body: string) => {
    writeFileSync(join(dir, name), `#!/bin/sh\n${body}\n`);
    chmodSync(join(dir, name), 0o755);
  };
  const curlScript = curlExit
    ? `echo "echo partial"; echo "curl: simulated download failure" >&2; exit ${curlExit}`
    : "echo 'echo installer'";
  writeFileSync(join(dir, "downs"), String(drops));
  writeFileSync(join(dir, "fails"), drops ? "1" : "0");
  // The network check answers once `downs` is spent; one download fails while `fails` is set.
  const probe = `case "$*" in *"-o /dev/null"*) echo "probe" >> "${log}"; d=$(cat "${dir}/downs"); [ "$d" -gt 0 ] && { echo $((d - 1)) > "${dir}/downs"; exit 7; }; exit 0;; esac`;
  const dropped = `if [ "$(cat "${dir}/fails")" = 1 ]; then echo 0 > "${dir}/fails"; echo "curl: (6) Could not resolve host" >&2; exit 6; fi`;
  stub("curl", `${probe}; echo "curl $*" >> "${log}"; ${dropped}; ${curlScript}`);
  // The wait between network checks takes no time here.
  stub("sleep", "exit 0");
  stub(
    "brew",
    `echo "brew $*" >> "${log}"
if [ "$*" = "install node" ]; then /bin/mv "${dir}/pending-npm" "${dir}/npm"; fi`,
  );
  stub("cargo", `echo "cargo $*" >> "${log}"`);
  // Only builtins: PATH holds nothing but these stubs.
  stub("bash", `IFS= read -r script; echo "bash <$script>" >> "${log}"`);
  // Keep the expected log stable even when the parent test runner exports the
  // Codex installer flag. Only the Codex command intentionally sets it.
  stub(
    "sh",
    `IFS= read -r script; if [ -n "$CODEX_NON_INTERACTIVE" ]; then echo "sh <$script> CODEX_NON_INTERACTIVE=$CODEX_NON_INTERACTIVE" >> "${log}"; else echo "sh <$script>" >> "${log}"; fi`,
  );
  stub(withNpm ? "npm" : "pending-npm", `if [ "$1" = prefix ]; then echo "$HOME"; else echo "npm $*" >> "${log}"; fi`);
  if (!withNpm) {
    // The Node an earlier Install fetched from nodejs.org (nodeBootstrap): npm installs with it.
    mkdirSync(join(dir, ".local/share/cmux-node/current/bin"), { recursive: true });
    stub(
      ".local/share/cmux-node/current/bin/npm",
      `if [ "$1" = prefix ]; then echo "$HOME"; else echo "npm $*" >> "${log}"; fi`,
    );
  }
  mkdirSync(join(dir, "bin"));
  for (const name of ["claude", "codex", "opencode", "gemini", "openclaw", "pi", "pi-acp", "dsh", "copilot"])
    stub(`bin/${name}`, `[ "$1" = --version ] || exit 2; exit ${broken ? 126 : 0}`);
  const result = Bun.spawnSync(["/bin/sh", "-c", command], { env: { PATH: dir, HOME: dir } });
  return {
    code: result.exitCode,
    log: readFileSync(log, "utf8").trim().split("\n").filter(Boolean),
  };
}

test("without npm, Install runs each vendor's own installer", () => {
  expect(run(INSTALL_COMMANDS.claude!, false)).toEqual({
    code: 0,
    log: ["curl -fsSL https://claude.ai/install.sh", "bash <echo installer>"],
  });
  expect(run(INSTALL_COMMANDS.codex!, false)).toEqual({
    code: 0,
    // Never a prompt: no tty, and it must not start Codex or remove another install.
    log: ["curl -fsSL https://chatgpt.com/codex/install.sh", "sh <echo installer> CODEX_NON_INTERACTIVE=1"],
  });
  expect(run(INSTALL_COMMANDS.opencode!, false)).toEqual({
    code: 0,
    log: ["curl -fsSL https://opencode.ai/install", "bash <echo installer>"],
  });
  // Gemini has no installer of its own: Node from nodejs.org, then npm, never Homebrew.
  const gemini = run(INSTALL_COMMANDS.gemini!, false);
  expect(gemini.code).toBe(0);
  expect(gemini.log.filter((line) => line.startsWith("brew "))).toEqual([]);
  expect(gemini.log.at(-1)).toBe("npm install -g @google/gemini-cli");
  expect(INSTALL_COMMANDS.muse).toContain("dev.meta.ai/install.sh");
});

// The script reader succeeds with an empty input; a failed curl must still fail Install.
test("without npm, offline and HTTP failures are reported by every vendor installer", () => {
  for (const harness of ["claude", "codex", "opencode"] as const) {
    for (const curlExit of [6, 22]) {
      const result = run(INSTALL_COMMANDS[harness]!, false, curlExit);
      expect(result.code).toBe(curlExit);
      expect(result.log.some((line) => line.startsWith("curl -fsSL "))).toBe(true);
    }
  }
});

test("with npm, Install keeps npm, and never also runs a vendor installer", () => {
  expect(run(INSTALL_COMMANDS.claude!, true)).toEqual({ code: 0, log: ["npm install -g @anthropic-ai/claude-code"] });
  expect(run(INSTALL_COMMANDS.codex!, true)).toEqual({ code: 0, log: ["npm install -g @openai/codex"] });
  expect(run(INSTALL_COMMANDS.opencode!, true)).toEqual({ code: 0, log: ["npm install -g opencode-ai"] });
  // Gemini and Muse keep their official install channels.
  expect(run(INSTALL_COMMANDS.gemini!, true)).toEqual({
    code: 0,
    log: ["npm install -g @google/gemini-cli"],
  });
  expect(INSTALL_COMMANDS.muse).toContain("dev.meta.ai/install.sh");
});

// First-run finding 6: the network dropped for 20 s during the Claude Code install and it stayed
// failed. Each real install command now waits for the network and runs again by itself.
test("without npm, a download the network dropped waits for the network, then installs by itself", () => {
  for (const harness of ["claude", "codex", "opencode"] as const) {
    const result = run(INSTALL_COMMANDS[harness]!, false, 0, 2);
    expect({ harness, code: result.code }).toEqual({ harness, code: 0 });
    const downloads = result.log.filter((line) => line.startsWith("curl -fsSL "));
    expect({ harness, downloads: downloads.length }).toEqual({ harness, downloads: 2 });
    // It checked the network until it answered, then ran the installer it downloaded.
    expect(result.log.filter((line) => line === "probe").length).toBeGreaterThanOrEqual(3);
    expect(result.log.at(-1)).toMatch(/^(bash|sh) <echo installer>/);
  }
});

const vendorScripts = [
  "claude",
  "codex",
  "opencode",
  "antigravity",
  "grok",
  "kiro",
  "cursor",
  "muse",
  "hermes",
  "prime",
  "omp",
] as const;

test("Pi installs both the RPC CLI and adapter; DeepSeek installs the ACP-capable dsh", () => {
  for (const [id, packages] of [
    ["pi", "@earendil-works/pi-coding-agent pi-acp"],
    // Every dsh release is a prerelease: only its dist-tag names one (`@deepseek-ai/dsh@*` matches none).
    ["deepseek", "@deepseek-ai/dsh@latest"],
    ["github-copilot-cli", "@github/copilot"],
  ] as const) {
    // DeepSeek first reads the Node range dsh needs (nodeFor); this npm names none.
    const view = id === "deepseek" ? [`npm view ${packages} engines.node`] : [];
    expect(run(INSTALL_COMMANDS[id]!, true)).toEqual({
      code: 0,
      log: [...view, `npm install -g --engine-strict ${packages}`],
    });
    // No npm: Node comes from nodejs.org (no Homebrew), then npm installs as above.
    const result = run(INSTALL_COMMANDS[id]!, false);
    expect(result.code).toBe(0);
    expect(result.log.filter((line) => line.startsWith("brew "))).toEqual([]);
    expect(result.log.at(-1)).toBe(`npm install -g --engine-strict ${packages}`);
  }
});

for (const harness of vendorScripts) {
  test(`${harness} never starts an installer from a partial download`, () => {
    const result = run(INSTALL_COMMANDS[harness]!, false, 18);
    expect(result.code).toBe(18);
    expect(result.log.filter((line) => /^(bash|sh) </.test(line))).toEqual([]);
  });

  test(`${harness} starts the installer exactly once after the network recovers`, () => {
    const result = run(INSTALL_COMMANDS[harness]!, false, 0, 2);
    expect(result.code).toBe(0);
    const starts = result.log.filter((line) => /^(bash|sh) </.test(line));
    expect(starts).toHaveLength(1);
    expect(starts[0]).toContain("<echo installer>");
  });
}

for (const id of ["claude", "codex", "gemini", "opencode", "openclaw", "pi", "deepseek", "github-copilot-cli"]) {
  test(`${id} rejects an npm install that left a broken launcher`, () => {
    expect(run(INSTALL_COMMANDS[id]!, true, 0, 0, true).code).toBe(126);
  });
}

test("Pi installs the maintained CLI together with its ACP adapter", () => {
  expect(run(INSTALL_COMMANDS.pi!, true)).toEqual({
    code: 0,
    log: ["npm install -g --engine-strict @earendil-works/pi-coding-agent pi-acp"],
  });
});

// Install sweep 2026-12-13: on a Mac with neither npm nor Homebrew, `brew install node` and
// `brew install gemini-cli` fail, and OpenClaw's own installer wants Homebrew (an admin prompt
// Install cannot show). Each npm-installed harness gets Node from nodejs.org instead: the current
// LTS for this Mac's architecture, its archive checked against SHASUMS256.txt, unpacked into
// ~/.local/share/cmux-node, then npm.
for (const id of ["gemini", "openclaw", "pi", "deepseek", "github-copilot-cli"]) {
  test(`${id} without npm or Homebrew installs Node from nodejs.org, checked, then uses npm`, () => {
    const command = INSTALL_COMMANDS[id]!;
    expect(command).not.toContain("brew install");
    expect(command).toContain("https://nodejs.org/dist/index.tab");
    expect(command).toContain("SHASUMS256.txt");
    expect(command).toContain(".local/share/cmux-node");
    expect(command).toContain("shasum -a 256");
  });
}

// Hermes' full install took 570 s in the sweep: a Python runtime, ffmpeg, Node, Chromium (191 MB)
// and cua-driver (66 MB). The browser and computer-use parts are optional (`hermes pm install`
// adds them later), so Install skips them.
test("Hermes installs without its optional browser and computer-use downloads", () => {
  expect(INSTALL_COMMANDS.hermes).toContain("--non-interactive --skip-browser --skip-computer-use");
});

/// Runs the Pi install with no npm and no Node yet, against a nodejs.org stub serving `index.tab`,
/// a real archive holding a stub npm, and `SHASUMS256.txt` with the archive's digest, or a wrong
/// one when `tampered`.
function fromNodejsOrg(tampered: boolean): { code: number; log: string[]; output: string } {
  const dir = mkdtempSync(join(tmpdir(), "harness-node-"));
  dirs.push(dir);
  const log = join(dir, "log");
  writeFileSync(log, "");
  const version = "v26.15.0";
  const arch = process.arch === "arm64" ? "arm64" : "x64";
  const name = `node-${version}-darwin-${arch}`;
  const dist = join(dir, "dist");
  mkdirSync(join(dist, name, "bin"), { recursive: true });
  writeFileSync(
    join(dist, name, "bin/npm"),
    `#!/bin/sh\nif [ "$1" = prefix ]; then echo "$HOME"; else echo "npm $*" >> "${log}"; fi\n`,
  );
  chmodSync(join(dist, name, "bin/npm"), 0o755);
  Bun.spawnSync(["/usr/bin/tar", "-czf", join(dist, `${name}.tar.gz`), "-C", dist, name]);
  const digest = new Bun.CryptoHasher("sha256").update(readFileSync(join(dist, `${name}.tar.gz`))).digest("hex");
  writeFileSync(
    join(dist, "index.tab"),
    "version\tdate\tfiles\tnpm\tv8\tuv\tzlib\topenssl\tmodules\tlts\tsecurity\n" +
      "v27.0.0\t2026-12-09\tosx-arm64-tar\t-\t-\t-\t-\t-\t-\t-\tfalse\n" +
      `${version}\t2026-12-08\tosx-arm64-tar\t-\t-\t-\t-\t-\t-\tLithium\tfalse\n`,
  );
  writeFileSync(join(dist, "SHASUMS256.txt"), `${tampered ? "0".repeat(64) : digest}  ${name}.tar.gz\n`);
  const bin = join(dir, "stubs");
  mkdirSync(bin);
  // curl URL -o FILE: the file of that name from the stub dist; the network check answers.
  writeFileSync(
    join(bin, "curl"),
    `#!/bin/bash\nout=; url=; while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift;; https://*) url=$1;; esac; shift; done\n` +
      `[ "$out" = /dev/null ] && exit 0\necho "curl $url" >> "${log}"\n/bin/cp "${dist}/\${url##*/}" "$out"\n`,
  );
  chmodSync(join(bin, "curl"), 0o755);
  mkdirSync(join(dir, "home/bin"), { recursive: true });
  for (const program of ["pi", "pi-acp"]) {
    writeFileSync(join(dir, "home/bin", program), "#!/bin/sh\nexit 0\n");
    chmodSync(join(dir, "home/bin", program), 0o755);
  }
  const result = Bun.spawnSync(["/bin/sh", "-c", INSTALL_COMMANDS.pi!], {
    env: { PATH: `${bin}:/usr/bin:/bin`, HOME: join(dir, "home"), TMPDIR: dir },
  });
  return {
    code: result.exitCode,
    log: readFileSync(log, "utf8").trim().split("\n").filter(Boolean),
    output: result.stdout.toString() + result.stderr.toString(),
  };
}

test("with no npm, Install fetches the current Node LTS, checks it, then installs with its npm", () => {
  const result = fromNodejsOrg(false);
  expect(result.code).toBe(0);
  const arch = process.arch === "arm64" ? "arm64" : "x64";
  expect(result.log).toEqual([
    "curl https://nodejs.org/dist/index.tab",
    `curl https://nodejs.org/dist/v26.15.0/node-v26.15.0-darwin-${arch}.tar.gz`,
    "curl https://nodejs.org/dist/v26.15.0/SHASUMS256.txt",
    "npm install -g --engine-strict @earendil-works/pi-coding-agent pi-acp",
  ]);
});

test("a Node archive that does not match nodejs.org's checksum is never unpacked or run", () => {
  const result = fromNodejsOrg(true);
  expect(result.code).toBe(1);
  expect(result.output).toContain("did not match its checksum");
  expect(result.log.filter((line) => line.startsWith("npm "))).toEqual([]);
});

/// The DeepSeek install on a Mac whose npm and Node exist: `fits` says whether that Node meets dsh's
/// `engines.node`. cmux's own Node (an earlier nodejs.org fetch, ~/.local/share/cmux-node) is there
/// too. Each npm logs which Node's it is; every `dsh` prints the `node` its `env node` would start.
function deepseekOnNode(fits: boolean): { code: number; log: string[]; launched: string } {
  const dir = mkdtempSync(join(tmpdir(), "harness-dsh-"));
  dirs.push(dir);
  const log = join(dir, "log");
  writeFileSync(log, "");
  const home = join(dir, "home");
  const write = (path: string, body: string) => {
    mkdirSync(join(path, ".."), { recursive: true });
    writeFileSync(path, `#!/bin/sh\n${body}\n`);
    chmodSync(path, 0o755);
  };
  const npm = (who: string, prefix: string) =>
    `case "$1" in prefix) echo "${prefix}";; root) echo "${prefix}/lib/node_modules";; view) echo "^24.22.3 || >=26.13.1";; *) echo "${who} npm $*" >> "${log}";; esac`;
  const dsh = `[ "$1" = --version ] && exit 0; command -v node`;
  const system = join(dir, "system");
  write(join(system, "npm"), npm("system", system));
  // The semver check (`node -e ...`): this Node meets the range only when `fits`.
  write(join(system, "node"), `exit ${fits ? 0 : 1}`);
  write(join(system, "bin/dsh"), dsh);
  const own = join(home, ".local/share/cmux-node/current");
  write(join(own, "bin/npm"), npm("cmux", own));
  write(join(own, "bin/node"), "exit 0");
  write(join(own, "bin/dsh"), dsh);
  const env = { PATH: `${system}:/usr/bin:/bin`, HOME: home, TMPDIR: dir };
  const result = Bun.spawnSync(["/bin/sh", "-c", INSTALL_COMMANDS.deepseek!], { env });
  // acpmux starts ~/.local/bin/dsh with the system Node first on PATH.
  const launcher = join(home, ".local/bin/dsh");
  const launched = Bun.spawnSync(["/bin/sh", "-c", `"${launcher}" --profile acp`], { env })
    .stdout.toString()
    .trim();
  return { code: result.exitCode, log: readFileSync(log, "utf8").trim().split("\n").filter(Boolean), launched };
}

// The person's Mac, 2026-12-14: Homebrew Node 26.9.0 while dsh 0.3.0-rc.2 needs ^24.22.3 || >=26.13.1,
// so npm found no release it would install (ETARGET). cmux's own Node, which meets it, installs and
// runs dsh instead, and the launcher acpmux finds starts it on that Node.
test("DeepSeek on a Node older than dsh needs installs and runs dsh with cmux's own Node", () => {
  const result = deepseekOnNode(false);
  expect(result.code).toBe(0);
  expect(result.log).toEqual(["cmux npm install -g --engine-strict @deepseek-ai/dsh@latest"]);
  expect(result.launched).toEndWith(".local/share/cmux-node/current/bin/node");
});

test("DeepSeek on a Node that meets dsh's range installs with that npm", () => {
  const result = deepseekOnNode(true);
  expect(result.code).toBe(0);
  expect(result.log).toEqual(["system npm install -g --engine-strict @deepseek-ai/dsh@latest"]);
});

// Ollama serves the models and OpenCode is the agent on them, so Install adds whichever is missing.
// Ollama's own install.sh ends a running Ollama and deletes the app it finds, so a Mac never runs it.
test("Ollama installs only what is missing, and never over an Ollama that is here", () => {
  const install = (present: readonly string[], unzips = true) => {
    const dir = mkdtempSync(join(tmpdir(), "harness-install-ollama-"));
    dirs.push(dir);
    const log = join(dir, "log");
    writeFileSync(log, "");
    const bin = join(dir, "stubs");
    mkdirSync(bin);
    mkdirSync(join(dir, "bin"));
    const stub = (path: string, body: string) => {
      writeFileSync(path, `#!/bin/sh\n${body}\n`);
      chmodSync(path, 0o755);
    };
    stub(join(bin, "uname"), "echo Darwin");
    stub(join(bin, "npm"), `if [ "$1" = prefix ]; then echo "${dir}"; else echo "npm $*" >> "${log}"; fi`);
    stub(join(dir, "bin/opencode"), "exit 0");
    stub(join(bin, "curl"), `echo "curl $2" >> "${log}"`);
    // The archive holds the app: unzip -q FILE -d DIR.
    stub(
      join(bin, "unzip"),
      `mkdir -p "$4/Ollama.app/Contents/Resources" && echo cli > "$4/Ollama.app/Contents/Resources/ollama"`,
    );
    if (!unzips) stub(join(bin, "unzip"), "exit 9");
    for (const name of present) stub(join(bin, name), "exit 0");
    const app = join(dir, "Ollama.app");
    const result = Bun.spawnSync(["/bin/sh", "-c", INSTALL_COMMANDS.ollama!], {
      env: { PATH: `${bin}:/usr/bin:/bin`, HOME: dir, TMPDIR: dir, OLLAMA_APP: app },
    });
    expect(result.exitCode === 0).toBe(unzips);
    // Done or failed, the download is gone.
    expect(readdirSync(dir).filter((name) => name.startsWith("cmux-ollama."))).toEqual([]);
    return {
      app,
      link: join(dir, ".local/bin/ollama"),
      log: readFileSync(log, "utf8").trim().split("\n").filter(Boolean),
    };
  };
  const fresh = install([]);
  expect(fresh.log).toEqual(["npm install -g opencode-ai", "curl https://ollama.com/download/Ollama-darwin.zip"]);
  // The link reaches the app's own CLI, which opens the app when it is not running.
  expect(readFileSync(fresh.link, "utf8")).toBe("cli\n");
  expect(install(["opencode"]).log).toEqual(["curl https://ollama.com/download/Ollama-darwin.zip"]);
  expect(install(["ollama"]).log).toEqual(["npm install -g opencode-ai"]);
  expect(install(["opencode", "ollama"]).log).toEqual([]);
  install([], false);
});
