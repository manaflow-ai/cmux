import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

// AutoCloud's own-login check (CMUX_AGENT_LOGIN_FILE_ONLY=1): only a login file the agent's own
// sign-in made on the machine counts, never a token the launch handed in through the env.

const script = path.join(import.meta.dirname, "../services/vms/images/devbox/agent-auth.sh");
const homes: string[] = [];
afterEach(() => {
  for (const home of homes.splice(0)) rmSync(home, { recursive: true, force: true });
});

function ownLogin(agent: string, home: string, env: Record<string, string>): boolean {
  const run = spawnSync("sh", ["-c", `. "$1" >/dev/null 2>&1 && cmux_agent_has_own_login "$2"`, "sh", script, agent], {
    env: { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, ...env },
  });
  return run.status === 0;
}

function home(): string {
  const dir = mkdtempSync(path.join(tmpdir(), "cmux-login-file-only-"));
  homes.push(dir);
  return dir;
}

test("an env token counts by default but not under the file-only check", () => {
  const h = home();
  expect(ownLogin("claude", h, { CLAUDE_CODE_OAUTH_TOKEN: "x" })).toBe(true);
  expect(ownLogin("claude", h, { CLAUDE_CODE_OAUTH_TOKEN: "x", CMUX_AGENT_LOGIN_FILE_ONLY: "1" })).toBe(false);
  expect(ownLogin("codex", h, { CODEX_API_KEY: "x", CMUX_AGENT_LOGIN_FILE_ONLY: "1" })).toBe(false);
});

test("a login file made on the machine counts under the file-only check", () => {
  const h = home();
  mkdirSync(path.join(h, ".claude"));
  writeFileSync(path.join(h, ".claude/.credentials.json"), JSON.stringify({ claudeAiOauth: { a: 1 } }));
  mkdirSync(path.join(h, ".codex"));
  writeFileSync(path.join(h, ".codex/auth.json"), JSON.stringify({ tokens: { id_token: "x" } }));
  expect(ownLogin("claude", h, { CMUX_AGENT_LOGIN_FILE_ONLY: "1" })).toBe(true);
  expect(ownLogin("codex", h, { CMUX_AGENT_LOGIN_FILE_ONLY: "1" })).toBe(true);
});
