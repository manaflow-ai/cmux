#!/usr/bin/env node
// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * Launches a built engine bundle the way the cmux app does and checks it comes up:
 *   - spawns `<bundle>/node <bundle>/server/bin.mjs --bootstrap-fd 3`
 *   - writes one DesktopBackendBootstrap JSON line on fd 3
 *   - keeps fd 4 (telemetry in) open and reads NDJSON on fd 5 (control out)
 *   - waits for {"type":"serverReady"} on fd 5, then GET /.well-known/cmux/environment = 200
 *
 *   <bundle>/node engine/scripts/smoke-bundle.mjs <bundle> [--port N] [--timeout-ms N]
 *
 * Exits 0 on success. The engine home is a fresh temp directory, removed afterwards.
 */
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
const bundle = args.find((arg) => !arg.startsWith("--"));
if (!bundle) {
  console.error("usage: smoke-bundle.mjs <bundle> [--port N] [--timeout-ms N]");
  process.exit(2);
}
const option = (name, fallback) => {
  const index = args.indexOf(name);
  return index >= 0 ? Number(args[index + 1]) : fallback;
};
const timeoutMs = option("--timeout-ms", 120_000);

async function freePort() {
  return await new Promise((resolvePort, reject) => {
    const server = createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      server.close(() => resolvePort(typeof address === "object" && address ? address.port : 0));
    });
  });
}

const port = option("--port", await freePort());
const engineHome = mkdtempSync(join(tmpdir(), "cmux-engine-smoke-"));
const bootstrap = {
  mode: "desktop",
  noBrowser: true,
  port,
  engineHome,
  host: "127.0.0.1",
  desktopBootstrapToken: randomBytes(32).toString("hex"),
  desktopBootstrapSecret: randomBytes(32).toString("hex"),
  desktopReadinessSecret: randomBytes(32).toString("hex"),
  tailscaleServeEnabled: false,
  tailscaleServePort: 443,
  desktopTelemetryFd: 4,
  desktopTelemetryControlFd: 5,
  desktopAppUpdate: false,
};

const root = resolve(bundle);
const child = spawn(join(root, "node"), [join(root, "server/bin.mjs"), "--bootstrap-fd", "3"], {
  cwd: engineHome,
  env: { ...process.env, CMUX_ENGINE_TELEMETRY: "0", DO_NOT_TRACK: "1" },
  stdio: ["ignore", "pipe", "pipe", "pipe", "pipe", "pipe"],
});
const started = Date.now();
const log = [];
const keep = (prefix) => (chunk) => {
  for (const line of String(chunk).split("\n")) if (line) log.push(`${prefix} ${line}`);
  if (log.length > 400) log.splice(0, log.length - 400);
};
child.stdout.on("data", keep("[out]"));
child.stderr.on("data", keep("[err]"));
child.stdio[3].end(`${JSON.stringify(bootstrap)}\n`);

let finished = false;
function finish(code, message) {
  if (finished) return;
  finished = true;
  console.log(message);
  if (code !== 0) console.log(log.slice(-80).join("\n"));
  child.kill("SIGTERM");
  const force = setTimeout(() => child.kill("SIGKILL"), 5_000);
  child.once("exit", () => {
    clearTimeout(force);
    rmSync(engineHome, { recursive: true, force: true });
    process.exit(code);
  });
}

child.once("exit", (code, signal) => {
  if (!finished) finish(1, `FAIL: engine exited early (code ${code}, signal ${signal})`);
});
const deadline = setTimeout(
  () => finish(1, `FAIL: no serverReady on fd 5 within ${timeoutMs} ms`),
  timeoutMs,
);

const control = createInterface({ input: child.stdio[5] });
control.on("line", async (line) => {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return;
  }
  log.push(`[fd5] ${line}`);
  if (message?.type !== "serverReady" || finished) return;
  const readyMs = Date.now() - started;
  clearTimeout(deadline);
  try {
    const response = await fetch(`http://127.0.0.1:${port}/.well-known/cmux/environment`, {
      headers: { accept: "application/json" },
    });
    const body = await response.text();
    if (response.status !== 200) {
      finish(1, `FAIL: /.well-known/cmux/environment returned ${response.status}: ${body.slice(0, 300)}`);
      return;
    }
    finish(
      0,
      `OK: serverReady after ${readyMs} ms on port ${port}; /.well-known/cmux/environment 200 ${body.slice(0, 300)}`,
    );
  } catch (error) {
    finish(1, `FAIL: health request: ${error}`);
  }
});
