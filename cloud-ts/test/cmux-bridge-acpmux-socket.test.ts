import { expect, test } from "bun:test";
import { fnv1a64, socketFor, socketPath } from "../apps/cmux-bridge/src/acpmux.ts";

// A fleet step's home is ~150 bytes: connect() on it fails EINVAL, so the bridge must reach the
// short alias acpmux bound instead (Chat move readback run 48087070755, L->C).
const longHome = `/Volumes/ephemeral0/cmux-ci/fleet-worker/steps/${"b".repeat(24)}/home/acpmux-builds/com.cmuxterm.app.nightly.side-chatmove-6585fd`;

test("fnv1a64 matches cmux-agent-pane-policy", () => {
  expect(fnv1a64("")).toBe(0xcbf29ce484222325n);
  expect(fnv1a64("a").toString(16)).toBe("af63dc4c8601ec8c");
});

test("a short home keeps its own socket", () => {
  expect(socketPath({ ACPMUX_HOME: "/Users/me/.acpmux" }, 501)).toBe("/Users/me/.acpmux/acpmux.sock");
});

test("a long home reaches acpmux's short alias of the home", () => {
  const path = socketPath({ ACPMUX_HOME: longHome }, 501);
  expect(path).toBe(`/tmp/acpmux-501/${fnv1a64(longHome).toString(16).padStart(16, "0")}.sock`);
  expect(Buffer.byteLength(path)).toBeLessThanOrEqual(103);
  // cmux-agent-pane-policy tests/socket_alias.rs pins the same path.
  expect(path).toBe("/tmp/acpmux-501/b5f5a8da8ed338c7.sock");
});

test("a long ACPMUX_SOCKET or --socket reaches the alias of that path", () => {
  const named = `${longHome}/acpmux.sock`;
  const alias = `/tmp/acpmux-501/${fnv1a64(named).toString(16).padStart(16, "0")}.sock`;
  expect(socketPath({ ACPMUX_SOCKET: named, ACPMUX_HOME: longHome }, 501)).toBe(alias);
  expect(socketFor(named, 501)).toBe(alias);
  expect(socketFor("/tmp/s.sock", 501)).toBe("/tmp/s.sock");
});
