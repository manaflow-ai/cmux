import { describe, expect, test } from "bun:test";
import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir, userInfo } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { baseStepPlan } from "../scripts/cmux-vm-image/bake";
import {
  CHAT_ADAPTER_PINS_PATH,
  CHAT_ADAPTERS_CAP_MB,
  CHAT_ADAPTERS_DIR,
  CHAT_ADAPTERS_HOME,
  chatAdapterInstallCommand,
  chatAdapters,
  chatAdaptersLinkCommand,
} from "../scripts/cmux-vm-image/chat-adapters";
import { BASE_INPUT_PATHS, isBaseInput } from "../scripts/cmux-vm-image/layers";
import { pageInScript } from "../scripts/cmux-vm-image/page-in";
import { runChild } from "./helpers/run-child";

const pins = { "@agentclientprotocol/claude-agent-acp": "1.2.3", "@zed-industries/codex-acp": "4.5.6" };

/** A folder standing in for the image: the adapters' root, the work user's home and a `bun` that only makes the files. */
function guest() {
  const dir = mkdtempSync(path.join(tmpdir(), "chat-adapters-"));
  const bin = path.join(dir, "bin");
  mkdirSync(bin);
  writeFileSync(
    path.join(bin, "bun"),
    `#!/bin/sh
for last in "$@"; do :; done
name=\${last##*/}; name=\${name%@*}
mkdir -p node_modules/.bin && printf '#!/bin/sh\\necho %s started\\n' "$name" > "node_modules/.bin/$name" && chmod 755 "node_modules/.bin/$name"
echo "$*" >> "${dir}/bun.log"
`,
  );
  chmodSync(path.join(bin, "bun"), 0o755);
  // coreutils' `timeout` is not on a Mac.
  writeFileSync(path.join(bin, "timeout"), '#!/bin/sh\nshift 3\nexec "$@"\n');
  chmodSync(path.join(bin, "timeout"), 0o755);
  // Owners are the image's work user's, which only root can give: `install -d -o U -g G -m M DIR...` makes the folders.
  writeFileSync(path.join(bin, "install"), '#!/bin/sh\nshift 7\nexec mkdir -p "$@"\n');
  writeFileSync(path.join(bin, "chown"), "#!/bin/sh\nexit 0\n");
  for (const tool of ["install", "chown"]) chmodSync(path.join(bin, tool), 0o755);
  const root = path.join(dir, "opt");
  const home = path.join(dir, "home", "cloud-v2");
  mkdirSync(path.dirname(home));
  const sh = (command: string) => runChild("sh", ["-c", command], { timeout: 20_000, env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
  return { dir, root, home, sh, options: { root, home, owner: userInfo().username } };
}

/** The machine's own check before it starts an agent (cmux-platform agent.ts adapterWait), with the download refused. */
const launcher = (home: string, agent: string, pkg: string, bin: string) => `
p="${home}/npm-${agent}"; _ok=""
[ -f "$p/.ok" ] && { IFS= read -r _ok < "$p/.ok" || :; }
if [ "$_ok" != '${pkg}' ]; then echo would-download; exit 43; fi
exec "$p/node_modules/.bin/${bin}"`;

describe("the chat adapters in the cmux VM image", () => {
  test("a chat's agent starts with no download on a machine of the image", async () => {
    const g = guest();
    try {
      for (const a of chatAdapters(pins)) expect((await g.sh(chatAdapterInstallCommand(a, g.root))).status).toBe(0);
      const linked = await g.sh(chatAdaptersLinkCommand(chatAdapters(pins), g.options));
      expect(linked.stderr).toBe("");
      expect(linked.status).toBe(0);
      for (const a of chatAdapters(pins)) {
        const started = await g.sh(launcher(g.home, a.agent, a.pkg, a.bin));
        expect(started.stdout.trim()).toBe(`${a.bin} started`);
      }
    } finally {
      rmSync(g.dir, { recursive: true, force: true });
    }
  });

  test("another version is downloaded as before, and its clean-up removes the link, never the baked tree", async () => {
    const g = guest();
    try {
      const [claude] = chatAdapters(pins);
      await g.sh(chatAdapterInstallCommand(claude, g.root));
      await g.sh(chatAdaptersLinkCommand([claude], g.options));
      const newer = await g.sh(launcher(g.home, "claude", "@agentclientprotocol/claude-agent-acp@9.9.9", claude.bin));
      expect(newer.stdout.trim()).toBe("would-download");
      const at = path.join(g.home, "npm-claude");
      expect(lstatSync(path.join(at, "node_modules")).isSymbolicLink()).toBe(true);
      // adapters.sh's own first step.
      await g.sh(`cd "${at}" && rm -rf node_modules bin lib package.json bun.lock`);
      expect(existsSync(path.join(g.root, "claude/node_modules/.bin", claude.bin))).toBe(true);
    } finally {
      rmSync(g.dir, { recursive: true, force: true });
    }
  });

  test("an adapter that did not install leaves no mark", async () => {
    const g = guest();
    try {
      const [claude] = chatAdapters(pins);
      expect((await g.sh(chatAdaptersLinkCommand([claude], g.options))).status).not.toBe(0);
      expect(existsSync(path.join(g.home, "npm-claude/.ok"))).toBe(false);
    } finally {
      rmSync(g.dir, { recursive: true, force: true });
    }
  });

  test("the versions are cloud-ts's exact pins, Claude first, and no package code runs", () => {
    const lock = JSON.parse(readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), "../..", CHAT_ADAPTER_PINS_PATH), "utf8")) as { adapters: Record<string, string> };
    expect(chatAdapters().map((a) => a.pkg).sort()).toEqual(Object.entries(lock.adapters).map(([n, v]) => `${n}@${v}`).sort());
    expect(chatAdapters().map((a) => a.agent)).toEqual(["claude", "codex"]);
    for (const a of chatAdapters()) expect(chatAdapterInstallCommand(a)).toContain("--ignore-scripts");
    expect(() => chatAdapters({ "@zed-industries/codex-acp": "latest" })).toThrow("exact pin");
    expect(chatAdaptersLinkCommand()).toContain(`-gt ${CHAT_ADAPTERS_CAP_MB}`);
    expect(CHAT_ADAPTERS_HOME).toBe("/home/cmux/.cmux/cloud-v2");
  });

  test("a new pin rebuilds the cached layers, and the full bake installs them after the npm cache", () => {
    expect(BASE_INPUT_PATHS as readonly string[]).toContain(CHAT_ADAPTER_PINS_PATH);
    expect(isBaseInput(CHAT_ADAPTER_PINS_PATH, new Set())).toBe(true);
    const plan = baseStepPlan({ agentTools: true, teamVm: false, devTree: false, layered: false });
    expect(plan.indexOf("installChatAdapters")).toBe(plan.indexOf("prefillDepCaches") + 1);
  });

  test("a clone reads them in before the other agents", () => {
    const script = pageInScript();
    expect(script).toContain(`${CHAT_ADAPTERS_DIR}/claude`);
    expect(script.indexOf(`${CHAT_ADAPTERS_DIR}/claude`)).toBeLessThan(script.indexOf("for b in claude"));
  });
});
