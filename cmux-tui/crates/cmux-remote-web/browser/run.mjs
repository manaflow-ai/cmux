// RFD 0083 slice 1 in a real browser: the cmux-remote-web wasm client, loaded in Playwright's Chromium,
// completes the daemon's own Noise XX handshake (examples/ws_daemon.rs runs cmux_remote's
// accept_secure_link behind a WebSocket), opens acpmux on the Tunnel lane and reads the daemon's
// JSON-RPC answer back; a daemon that refuses the device is heard with its reason.
//
//   node browser/run.mjs --pkg DIR --daemon BIN [--webviews DIR]
//
// DIR is `wasm-bindgen --target web` output for cmux_remote_web.wasm, BIN the built ws_daemon example,
// --webviews the folder whose node_modules has playwright (default ../../../webviews from the repo).
import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import { createRequire } from "node:module";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const args = Object.fromEntries(
  process.argv
    .slice(2)
    .reduce((pairs, arg, i, all) => (arg.startsWith("--") ? [...pairs, [arg.slice(2), all[i + 1]]] : pairs), []),
);
const pkg = path.resolve(args.pkg ?? "");
const daemonBin = path.resolve(args.daemon ?? "");
const webviews = path.resolve(args.webviews ?? path.join(here, "../../../../webviews"));
for (const [what, file] of [
  ["--pkg", path.join(pkg, "cmux_remote_web.js")],
  ["--daemon", daemonBin],
]) {
  if (!fs.existsSync(file)) throw new Error(`${what}: ${file} does not exist`);
}
const { chromium } = createRequire(path.join(webviews, "package.json"))("playwright");

const children = [];
async function daemon(...extra) {
  const child = spawn(daemonBin, extra, { stdio: ["ignore", "pipe", "inherit"] });
  children.push(child);
  const lines = readline.createInterface({ input: child.stdout });
  const deadline = setTimeout(() => child.kill(), 30_000);
  for await (const line of lines) {
    const match = /^listening (ws:\/\/\S+)$/.exec(line);
    if (match) {
      clearTimeout(deadline);
      return match[1];
    }
  }
  throw new Error(`ws_daemon ${extra.join(" ")} exited before it listened`);
}

const types = { ".html": "text/html", ".js": "text/javascript", ".wasm": "application/wasm" };
const server = http.createServer((request, response) => {
  const name = new URL(request.url, "http://x").pathname;
  const file = name.startsWith("/pkg/")
    ? path.join(pkg, path.basename(name))
    : path.join(here, path.basename(name === "/" ? "index.html" : name));
  if (!fs.existsSync(file)) return response.writeHead(404).end();
  response.writeHead(200, { "Content-Type": types[path.extname(file)] ?? "application/octet-stream" });
  fs.createReadStream(file).pipe(response);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const page_url = `http://127.0.0.1:${server.address().port}/`;

const failures = [];
const check = (ok, what, got) => {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok ? "" : `: ${JSON.stringify(got)}`}`);
  if (!ok) failures.push(what);
};

let browser;
try {
  const [granting, refusing] = await Promise.all([daemon(), daemon("--refuse", "device revoked")]);
  browser = await chromium.launch();
  const page = await browser.newPage();
  page.on("console", (message) => console.log(`page: ${message.text()}`));
  page.on("pageerror", (error) => console.log(`page error: ${error.message}`));
  await page.goto(page_url);
  await page.waitForFunction(() => typeof window.remoteWebCheck === "function");

  const request = '{"jsonrpc":"2.0","id":7,"method":"initialize"}';
  const line = JSON.stringify({ id: 8, cmd: "identify", padding: "x".repeat(200_000) });
  const call = ([url, body, control]) => window.remoteWebCheck(url, body, control);
  const accepted = await page.evaluate(call, [granting, request, line]);
  check(!accepted.error, "the daemon accepts the browser's handshake", accepted);
  check(accepted.states?.includes("established"), "the client reaches established", accepted);
  const answer = accepted.event ? JSON.parse(accepted.event) : null;
  check(answer?.id === 7 && answer?.result?.echo === request, "acpmux JSON-RPC crosses both ways", accepted);
  check(accepted.control === line, "a session daemon line of many packets crosses both ways", accepted.error);

  const refused = await page.evaluate(call, [refusing, request, line]);
  check(
    typeof refused.error === "string" && refused.error.includes("device revoked"),
    "a refused browser hears the daemon's reason",
    refused,
  );
} finally {
  await browser?.close();
  server.close();
  for (const child of children) child.kill();
}
if (failures.length) {
  console.error(`remote-web browser check: ${failures.length} failed`);
  process.exit(1);
}
console.log("remote-web browser check: all passed");
