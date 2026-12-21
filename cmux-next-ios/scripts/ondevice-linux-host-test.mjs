// The on-device Linux guest's host (CmuxMobileSandbox Resources/linux/linux-host.js) against the real v86 build,
// in Node, with no phone: boot, the agent's commands (folder kept, exit status, a 20 KB command, a timeout
// that keeps the shell, UTF-8), the console's window size, typing, and nothing of the agent's plumbing on the
// person's screen after the handover.
//
//   node cmux-next-ios/scripts/ondevice-linux-host-test.mjs
import { createRequire } from "module";
const require = createRequire(import.meta.url);
import { fileURLToPath } from "url";
const D = fileURLToPath(new URL("../CmuxMobileKit/Sources/CmuxMobileSandbox/Resources/linux", import.meta.url));
const HOST = D + "/linux-host.js";
const { V86 } = require(D + "/libv86.js");
const { createLinuxHost } = require(HOST);
let tty = ""; const results = {}; const phases = [];
const waiters = [];
const host = createLinuxHost(V86, { base: D + "/", motd: "Welcome to Linux on this iPhone.\n" }, (e) => {
  if (e.type === "tty") tty += e.data;
  else if (e.type === "phase") { phases.push(e.phase); if (e.phase === "error") { console.log("ERROR", e.detail); process.exit(1); } }
  else if (e.type === "exec") results[e.id] = e;
  else if (e.type === "metrics") console.log("bootMs", e.bootMs);
  for (const w of waiters.splice(0)) w();
});
const until = (f, ms = 120000) => new Promise((res, rej) => { const t0 = Date.now();
  const check = () => { if (f()) return res(); if (Date.now() - t0 > ms) return rej(new Error("timeout")); waiters.push(check); setTimeout(check, 50); }; check(); });
const run = async (id, cmd, t) => { host.exec(id, cmd, t); await until(() => results[id], 120000); return results[id]; };
const fail = (m) => { console.log("FAIL", m); process.exit(1); };
await until(() => phases.includes("ready"), 180000);
console.log("phases", phases.join(","));
const a = await run("a", "mkdir -p proj && cd proj && printf 'print(6*7)\\n' > a.lua && lua a.lua");
if (a.status !== 0 || a.output.trim() !== "42") fail("a " + JSON.stringify(a));
const b = await run("b", "pwd; ls");
if (!b.output.includes("/root/proj") || !b.output.includes("a.lua")) fail("b " + JSON.stringify(b));
const c = await run("c", "false");
if (c.status !== 1) fail("c " + JSON.stringify(c));
const d = await run("d", "echo before; sleep 100", 1500);
if (!d.timedOut || !d.output.includes("before")) fail("d " + JSON.stringify(d));
const e = await run("e", "echo still-alive; echo \"ünïcode ✓\"");
if (!e.output.includes("still-alive") || !e.output.includes("ünïcode ✓")) fail("e " + JSON.stringify(e));
const big = "x".repeat(20000) + "END";
const g = await run("g", "printf '%s' '" + big + "' > big.txt; wc -c < big.txt; tail -c 3 big.txt");
if (!g.output.includes("20003") || !g.output.includes("END")) fail("g " + JSON.stringify(g.output.slice(0, 200)));
host.resize(44, 30);
await new Promise(r => setTimeout(r, 1500));
const f = await run("f", "stty -F /dev/ttyS0 size");
if (f.output.trim() !== "30 44") fail("f " + JSON.stringify(f));
const before = tty.length;
host.sendTTY("echo typed-$((40+2))\r");
await until(() => tty.slice(before).includes("typed-42"), 10000);
const shown = tty.slice(tty.lastIndexOf("\u001b[3J"));
if (shown.includes("CMUX") || shown.includes("ttyS1") || !shown.includes("Welcome to Linux")) fail("agent plumbing leaked into the terminal: " + JSON.stringify(shown));
console.log("timings", Object.values(results).map(r => r.id + "=" + r.ms + "ms").join(" "));
console.log("terminal tail", JSON.stringify(tty.slice(-160)));
console.log("PASS"); host.destroy(); process.exit(0);
