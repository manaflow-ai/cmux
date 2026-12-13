import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { socketPath } from "../apps/cmux-bridge/src/acpmux.ts";

// The bridge dials the daemon socket every other client resolves: the shared cases of
// cmux-agent-pane-policy (its Rust and Swift twins read the same file).
const cases = JSON.parse(
  readFileSync(join(import.meta.dir, "../../cmux-tui/crates/cmux-agent-pane-policy/tests/cases/environment.json"), "utf8"),
) as { sockets: [string, number, string][]; configured_sockets: [string, string, number, string][] };

test("a home's socket matches the shared cases, the short alias past 96 bytes included", () => {
  expect(cases.sockets.length).toBeGreaterThan(1);
  for (const [home, uid, want] of cases.sockets) expect(socketPath({ ACPMUX_HOME: home }, uid)).toBe(want);
});

test("a configured socket matches the shared cases: past 103 bytes it maps to the alias acpmux binds", () => {
  expect(cases.configured_sockets.length).toBeGreaterThan(1);
  for (const [configured, home, uid, want] of cases.configured_sockets) {
    expect(socketPath({ ACPMUX_SOCKET: configured, ACPMUX_HOME: home }, uid)).toBe(want);
  }
});

test("the chat move readback's step home (run 48087070755) dials the alias, not a path connect refuses", () => {
  const home = "/Volumes/ephemeral0/cmux-ci/fleet-worker/steps/bf8198498c69da1a4fe300e9/home/.acpmux/builds/com.cmuxterm.app.nightly.side-chatmove-6585fd";
  const got = socketPath({ ACPMUX_SOCKET: `${home}/acpmux.sock`, ACPMUX_HOME: home }, 501);
  expect(got).toMatch(/^\/tmp\/acpmux-501\/[0-9a-f]{16}\.sock$/);
});

test("a shared browser proxy follows the socket the daemon binds, the alias for a long configured path", async () => {
  const { ownerFromEnv } = await import("../apps/cmux-bridge/src/browser-shared.ts");
  const long = `/${"e".repeat(110)}/s.sock`;
  expect(ownerFromEnv({ ACPMUX_SOCKET: long }, 1)).toEqual({ socket: socketPath({ ACPMUX_SOCKET: long }) });
  expect(ownerFromEnv({ ACPMUX_SOCKET: "/tmp/x/s.sock" }, 1)).toEqual({ socket: "/tmp/x/s.sock" });
});
