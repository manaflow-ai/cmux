// launchCredentialResendProgram against a fake acpmux socket: a credentials.pending answer is redelivered, as the
// Mac does, not a failed step (staging, 2026-12-05: "credential re-sent on the link's return" red on every run).
import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { launchCredentialResendProgram } from "./cloud-journey";

const pending = { code: -32000, message: "the refreshed credential is waiting for a quiet agent", data: { reason: "credentials.pending", retryable: true } };
const cleanups: (() => void)[] = [];
afterEach(() => cleanups.splice(0).forEach((c) => c()));

/** A daemon that answers credentials.update pending `pendingTimes` times (Infinity: always), then restart "now". */
async function fakeDaemon(pendingTimes: number): Promise<{ sock: string; updates: () => number }> {
  const dir = mkdtempSync(path.join(tmpdir(), "resend-"));
  const sock = path.join(dir, "acpmux.sock");
  let updates = 0;
  const server: Server = createServer((c) => {
    let buf = "";
    c.on("data", (d) => {
      buf += d.toString();
      let nl;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const m = JSON.parse(buf.slice(0, nl));
        buf = buf.slice(nl + 1);
        if (m.method === "initialize") c.write(`${JSON.stringify({ jsonrpc: "2.0", id: m.id, result: {} })}\n`);
        else if (updates++ < pendingTimes) c.write(`${JSON.stringify({ jsonrpc: "2.0", id: m.id, error: pending })}\n`);
        else c.write(`${JSON.stringify({ jsonrpc: "2.0", id: m.id, result: { restart: "now" } })}\n`);
      }
    });
  });
  await new Promise<void>((r) => server.listen(sock, r));
  cleanups.push(() => { server.close(); rmSync(dir, { recursive: true, force: true }); });
  return { sock, updates: () => updates };
}

function run(sock: string, waitS: number) {
  const p = Bun.spawn(["bash", "-c", launchCredentialResendProgram("s1", "CLAUDE_CODE_OAUTH_TOKEN", "tok", waitS)], {
    env: { ...process.env, ACPMUX_SOCKET: sock, HOME: "/nonexistent" }, stdout: "pipe", stderr: "pipe",
  });
  return p.exited.then(async (code) => ({ code, out: await new Response(p.stdout).text() }));
}

test("a pending answer is redelivered until the agent carries it", async () => {
  const d = await fakeDaemon(1);
  const r = await run(d.sock, 10);
  expect(r.code).toBe(0);
  expect(r.out).toContain("@@resent now");
  expect(d.updates()).toBe(2);
}, 20_000);

test("still pending at the bound: held for the next start, reported as such", async () => {
  const d = await fakeDaemon(Infinity);
  const r = await run(d.sock, 1);
  expect(r.code).toBe(0);
  expect(r.out).toContain("@@resent pending");
  expect(d.updates()).toBeGreaterThanOrEqual(2);
}, 20_000);
