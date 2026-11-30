import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { modelStubPrograms } from "./cloud-journey";

// rfd0135: agent_auth in stub run 46529236535 was a serial chain, login 7.1 s -> code-mode host 2.8 s -> model stub
// 8.7 s -> start 6.6 s. The host read and the stub's launch need no login; only the stub's point half (the agent's
// config names the stub) must follow the login installer, which rewrites the same config file.

const opts = (provider: "claude" | "codex") => ({
  file: "/home/cmux/.cmux/journey-model-stub.py",
  script: "/home/cmux/.cmux/journey-model-stub.json",
  ready: "/home/cmux/.cmux/journey-model-stub.ready",
  pidFile: "/home/cmux/.cmux/journey-model-stub.pid",
  log: "/home/cmux/.cmux/journey-model-stub.log",
  nonce: "abc123",
  provider,
  agentAuthDir: "/etc/cmux/agent-auth",
  noLogin: false,
});

describe("model stub programs split into launch and point", () => {
  for (const provider of ["codex", "claude"] as const) {
    test(`${provider}: launch touches no agent config and prints the port`, () => {
      const { launch } = modelStubPrograms(opts(provider));
      expect(launch).not.toContain("config.toml");
      expect(launch).not.toContain("settings.json");
      expect(launch).not.toContain("stub-ready");
      expect(launch).toContain('echo "@@port $port"');
      expect(launch).toContain("--nonce 'abc123'");
    });

    test(`${provider}: point names the stub and prints stub-ready`, () => {
      const { point } = modelStubPrograms(opts(provider));
      const p = point("39935");
      expect(p.startsWith("python3 - 39935 ")).toBe(true);
      expect(p).toContain("stub-ready");
      expect(point('"$port"').startsWith('python3 - "$port" ')).toBe(true);
    });
  }

  test("point refuses anything but a port number or the launch's shell word", () => {
    const { point } = modelStubPrograms(opts("codex"));
    expect(() => point("1; rm -rf /")).toThrow();
    expect(() => point("")).toThrow();
  });
});

describe("agent_auth: the journey's login-free checks start beside the login", () => {
  const src = readFileSync(join(import.meta.dir, "cloud-journey.ts"), "utf8");
  const loginMark = src.indexOf('J.firstText.mark("login");');
  const readyMark = src.indexOf('J.firstText.mark("login_ready");');

  test("the stub launch and the code-mode host read start before the login step", () => {
    expect(loginMark).toBeGreaterThan(0);
    const launchCall = src.lastIndexOf("launchModelStub(created.id, exec)", loginMark);
    const hostCall = src.lastIndexOf("codeModeHostCheck()", loginMark);
    expect(launchCall).toBeGreaterThan(src.lastIndexOf("const created = reuse", loginMark));
    expect(hostCall).toBeGreaterThan(src.lastIndexOf("const created = reuse", loginMark));
  });

  test("the stub's point half runs only after login_ready", () => {
    expect(readyMark).toBeGreaterThan(loginMark);
    const point = src.indexOf("pointModelStub(launched, exec)");
    expect(point).toBeGreaterThan(readyMark);
    // and nothing between the login mark and login_ready points the stub
    expect(src.slice(loginMark, readyMark)).not.toContain("pointModelStub(");
    expect(src.slice(loginMark, readyMark)).not.toContain("setUpModelStub(");
  });
});
