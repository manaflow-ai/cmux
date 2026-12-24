#!/usr/bin/env bun
// Runs the real bridge as it ships (Cloud only), with stand-ins for tailscale and the Cloud helper,
// then tries to get in every way a wrong caller could. Usage: bun scripts/check-bridge-access.mjs
import { spawn } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
const R = mkdtempSync(join(tmpdir(), "bridge-access-"));
const S = join(import.meta.dir, "mac-bridge.mjs");
mkdirSync(`${R}/dist`);
writeFileSync(`${R}/dist/mac.html`, "page");
const gate = crypto.randomUUID() + crypto.randomUUID(),
  O = "https://mac.example.ts.net:8450";
writeFileSync(`${R}/gate`, gate, { mode: 0o600 });
chmodSync(`${R}/gate`, 0o600);
writeFileSync(
  `${R}/ts`,
  `#!/bin/sh\ncase "$3" in 100.64.0.1) id=phone;; 100.64.0.2) id=laptop;; *) exit 1;; esac\necho "{\\"Node\\":{\\"StableID\\":\\"$id\\",\\"Name\\":\\"$id.x.\\"},\\"UserProfile\\":{\\"LoginName\\":\\"me@example.com\\"}}"\n`,
  { mode: 0o755 },
);
writeFileSync(`${R}/helper`, `#!/bin/sh\necho ran >> ${R}/helper-ran\nsleep 20\n`, { mode: 0o755 });
const base = [
  "--dist",
  `${R}/dist`,
  "--login",
  "me@example.com",
  "--device",
  "phone",
  "--origin",
  O,
  "--gate",
  `${R}/gate`,
  "--tailscale",
  `${R}/ts`,
  "--port",
  "8475",
  "--cloud",
  `${R}/helper`,
  "--cloud-state",
  `${R}/c`,
  "--cloud-layout",
  `${R}/l`,
  "--cloud-page",
  `${R}/p`,
];
const run = (args) => spawn(process.execPath, [S, ...args], { stdio: ["ignore", "pipe", "pipe"] });
let bad = 0;
const check = (name, ok) => {
  console.log(ok ? "PASS" : "FAIL", name);
  if (!ok) bad++;
};
const code = (args) =>
  new Promise((r) => {
    const c = run(args);
    const t = setTimeout(() => {
      c.kill();
      r("ran");
    }, 2500);
    c.on("exit", (x) => {
      clearTimeout(t);
      r(x);
    });
  });
const without = (flag) => {
  const i = base.indexOf(flag);
  return base.toSpliced(i, 2);
};
const starts = await Promise.all(
  ["--device", "--login", "--gate", "--origin", "--cloud"].map((f) => code(without(f)).then((x) => [f, x])),
);
for (const [f, x] of starts) check(`does not start without ${f}`, x === 2);
chmodSync(`${R}/gate`, 0o644);
check("does not start with a gate file others can read", (await code(base)) === 2);
chmodSync(`${R}/gate`, 0o600);
const bridge = run(base);
let log = "";
bridge.stdout.on("data", (d) => (log += d));
bridge.stderr.on("data", (d) => (log += d));
await new Promise((r) => setTimeout(r, 700));
const good = {
  host: "mac.example.ts.net:8450",
  "tailscale-user-login": "me@example.com",
  "x-forwarded-for": "100.64.0.1",
};
const get = async (path, h = {}, method = "GET") =>
  (await fetch(`http://127.0.0.1:8475${path}`, { method, headers: { ...good, ...h } })).status;
check("the phone gets the page", (await get(`/${gate}/`)) === 200);
check("a local program without the gate is refused", (await get("/")) === 403);
check("a wrong gate is refused", (await get(`/${"x".repeat(72)}/`)) === 403);
check(
  "another device on the same login is refused",
  (await get(`/${gate}/`, { "x-forwarded-for": "100.64.0.2" })) === 403,
);
check("an unknown address is refused", (await get(`/${gate}/`, { "x-forwarded-for": "100.64.0.9" })) === 403);
check("no address is refused", (await get(`/${gate}/`, { "x-forwarded-for": "" })) === 403);
check(
  "a list of addresses is refused",
  (await get(`/${gate}/`, { "x-forwarded-for": "100.64.0.1, 100.64.0.2" })) === 403,
);
check("another login is refused", (await get(`/${gate}/`, { "tailscale-user-login": "you@example.com" })) === 403);
check("another host name is refused", (await get(`/${gate}/`, { host: "evil.example" })) === 403);
check("no POST", (await get(`/${gate}/`, {}, "POST")) === 405);
check("no agent pane of this Mac", (await get(`/${gate}/app/index.html`)) === 404);
check(
  "no file outside the page",
  (await get(`/${gate}/%2e%2e%2fgate`)) === 404 && (await get(`/${gate}/..%2f..%2fgate`)) === 404,
);
const ws = (path, h = {}) =>
  new Promise((r) => {
    const w = new WebSocket(`ws://127.0.0.1:8475${path}`, { headers: { ...good, origin: O, ...h } });
    w.onopen = () => r(w);
    w.onerror = w.onclose = () => r(null);
  });
check("a socket from another page is refused", !(await ws(`/${gate}/session`, { origin: "https://evil.example" })));
check("a socket without the gate is refused", !(await ws("/session")));
check("a socket from another device is refused", !(await ws(`/${gate}/session`, { "x-forwarded-for": "100.64.0.2" })));
check("the agent pane socket is gone", !(await ws(`/${gate}/app/ws`)));
check("a refused caller never started the Cloud helper", !existsSync(`${R}/helper-ran`));
const w = await ws(`/${gate}/session`);
const got = [];
w.onmessage = (m) => got.push(JSON.parse(m.data));
for (const [i, c] of [
  "new-workspace",
  "new-tab",
  "split",
  "close-workspace",
  "start-chat",
  "first-message",
  "trust-folder",
  "shutdown-daemon",
  "send",
].entries())
  w.send(
    JSON.stringify({
      t: "cmd",
      id: i,
      cmd: c,
      args: { pane: 1, surface: 1, workspace: 1, dir: "right", text: "x", cwd: "/", prompt: "abcdefgh12" },
    }),
  );
for (const t of ["studio", "studio-op", "open", "chat", "in", "say", "look", "pane", "answer", "stop"])
  w.send(JSON.stringify({ t, surface: 1, data: "id\r", text: "x", key: "k" }));
w.send("null");
w.send("{");
await new Promise((r) => setTimeout(r, 500));
const done = got.filter((m) => m.t === "done");
check("every Mac command is refused", done.length === 9 && done.every((m) => m.error));
check(
  "the page gets Cloud only",
  got.some(
    (m) =>
      m.t === "state" &&
      m.sidebar.mac === false &&
      m.changed.length === 0 &&
      m.sidebar.rows.every((r) => r.id === "cloud"),
  ),
);
check(
  "nothing of this Mac is answered",
  got.every((m) => ["done", "state"].includes(m.t)),
);
check(
  "it still runs and wrote who came",
  (await get(`/${gate}/`)) === 200 && /opened by phone/.test(log) && /refused gate/.test(log) && !log.includes(gate),
);
if (bad) console.log(log);
bridge.kill();
console.log(bad ? `${bad} FAILED` : "all pass");
process.exit(bad ? 1 : 0);
