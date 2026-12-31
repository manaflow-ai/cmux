// l10n-allow-file: benchmark output, not shipped UI.
// What the agent pane writes to disk while its chats sit idle (goal idle-gpu-disk). Loads the real pane page, one page per
// idle chat, in Chromium with a persistent profile, under strace, and over MEASURE_S (after SETTLE_S) reports:
//   proc io       write_bytes and wchar summed over the Chromium process tree (/proc/PID/io deltas);
//   files         bytes written per file (strace -y write/pwrite64/writev), profile files first;
//   storage       Storage.prototype.setItem calls, bytes and changed values per key (an init-script wrapper);
//   ws frames     frames each page received, per JSON-RPC method (snapshot receives).
// Setup (a daemon with N idle fake chats plus the Vite dev server) is bench/idle-pane-disk.sh, which runs this:
//   bash bench/idle-pane-disk.sh [chats=10] [settleS=60] [measureS=600]
// Direct: URLS_FILE=<one pane URL per line> OUT=<dir> bun bench/idle-pane-disk.bench.ts [settleS] [measureS]
/// <reference types="bun" />
import fs from "node:fs";
import path from "node:path";
import { chromium } from "playwright";

const SETTLE_S = Number(process.argv[2] ?? 60);
const MEASURE_S = Number(process.argv[3] ?? 600);
const OUT = path.resolve(process.env.OUT ?? "/tmp/idle-pane-disk");
const urls = fs
  .readFileSync(process.env.URLS_FILE ?? path.join(OUT, "urls.txt"), "utf8")
  .split("\n")
  .filter(Boolean);
const REAL =
  process.env.CHROME_BIN ??
  path.join(process.env.HOME ?? "", ".cache/ms-playwright/chromium-1234/chrome-linux64/chrome");
fs.mkdirSync(OUT, { recursive: true });
const profile = path.join(OUT, "profile");
fs.mkdirSync(profile, { recursive: true });
const straceOut = path.join(OUT, "strace.txt");
const wrapper = path.join(OUT, "chrome-strace.sh");
fs.writeFileSync(
  wrapper,
  `#!/bin/sh\nexec strace -f -ttt -s 0 -y -e trace=write,pwrite64,writev,pwritev,pwritev2 -o ${straceOut} -- ${REAL} "$@"\n`,
);
fs.chmodSync(wrapper, 0o755);

// Counts setItem per key: calls, bytes (UTF-16 length x2 as Chromium stores it), and how many changed the stored value.
const initScript = () => {
  const stats: Record<string, { calls: number; bytes: number; changed: number }> = {};
  (window as unknown as { __setItemStats: typeof stats }).__setItemStats = stats;
  const orig = Storage.prototype.setItem;
  Storage.prototype.setItem = function (key: string, value: string) {
    const kind = this === window.sessionStorage ? "session" : "local";
    const k = `${kind}:${key}`;
    const s = (stats[k] ??= { calls: 0, bytes: 0, changed: 0 });
    s.calls++;
    s.bytes += (key.length + String(value).length) * 2;
    if (this.getItem(key) !== String(value)) s.changed++;
    return orig.call(this, key, value);
  };
  const idb = indexedDB.open.bind(indexedDB);
  (window as unknown as { __idbOpens: string[] }).__idbOpens = [];
  indexedDB.open = (name: string, v?: number) => {
    (window as unknown as { __idbOpens: string[] }).__idbOpens.push(name);
    return idb(name, v);
  };
};

type ProcIo = { write_bytes: number; wchar: number; comm: string };
function procTree(root: number): number[] {
  const kids = new Map<number, number[]>();
  for (const d of fs.readdirSync("/proc")) {
    if (!/^\d+$/.test(d)) continue;
    try {
      const stat = fs.readFileSync(`/proc/${d}/stat`, "utf8");
      const ppid = Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1]);
      kids.set(ppid, [...(kids.get(ppid) ?? []), Number(d)]);
    } catch {}
  }
  const out: number[] = [];
  const walk = (p: number) => {
    out.push(p);
    for (const c of kids.get(p) ?? []) walk(c);
  };
  walk(root);
  return out;
}
function readIo(pids: number[]): Map<number, ProcIo> {
  const m = new Map<number, ProcIo>();
  for (const pid of pids) {
    try {
      const io = Object.fromEntries(
        fs
          .readFileSync(`/proc/${pid}/io`, "utf8")
          .trim()
          .split("\n")
          .map((l) => l.split(": "))
          .map(([k, v]) => [k, Number(v)]),
      );
      const cmd = fs.readFileSync(`/proc/${pid}/cmdline`, "utf8");
      const comm =
        (/--type=(\S+)/.exec(cmd)?.[1] ?? "browser") +
        (/--utility-sub-type=(\S+)/.exec(cmd)?.[1] ? `:${/--utility-sub-type=(\S+)/.exec(cmd)?.[1]}` : "");
      m.set(pid, { write_bytes: io.write_bytes, wchar: io.wchar, comm });
    } catch {}
  }
  return m;
}
function sizes(dir: string): Map<string, number> {
  const m = new Map<string, number>();
  const walk = (d: string) => {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      try {
        if (e.isDirectory()) walk(p);
        else m.set(path.relative(profile, p), fs.statSync(p).size);
      } catch {}
    }
  };
  walk(dir);
  return m;
}

// A short TMPDIR: Chromium's singleton socket path must fit a sockaddr_un.
const tmp = path.join(OUT, "tmp");
fs.mkdirSync(tmp, { recursive: true });
const context = await chromium.launchPersistentContext(profile, {
  headless: true,
  executablePath: wrapper,
  env: { ...process.env, TMPDIR: tmp },
  viewport: { width: 1000, height: 800 },
});
await context.addInitScript(initScript);
const frames: Record<string, number>[] = [];
const pages = [];
for (const [i, url] of urls.entries()) {
  const page = await context.newPage();
  const counts: Record<string, number> = {};
  frames.push(counts);
  page.on("websocket", (ws) =>
    ws.on("framereceived", ({ payload }) => {
      const text = typeof payload === "string" ? payload : payload.toString();
      let method = "?";
      try {
        const v = JSON.parse(text);
        method = v.method ?? (v.id !== undefined ? "response" : "?");
        if (v.method === "session/update") method += `:${v.params?.update?.sessionUpdate ?? "?"}`;
      } catch {}
      counts[method] = (counts[method] ?? 0) + 1;
      counts.__bytes = (counts.__bytes ?? 0) + text.length;
    }),
  );
  await page.goto(url);
  pages.push(page);
  console.error(`page ${i} loaded`);
}
const straceLines = () => fs.readFileSync(straceOut, "utf8").split("\n");
// The strace wrapper (its argv names this profile); the Chromium tree is its children. Chromium rewrites its own argv into one
// string, so match the wrapper, not the browser. The strace process itself is left out of the sums (it writes strace.txt).
const stracePid = Number(
  fs.readdirSync("/proc").find((d) => {
    if (!/^\d+$/.test(d)) return false;
    try {
      const args = fs.readFileSync(`/proc/${d}/cmdline`, "utf8").split("\0");
      return args[0] === "strace" && args.includes(`--user-data-dir=${profile}`);
    } catch {
      return false;
    }
  }),
);
const chromeTree = () => procTree(stracePid).filter((p) => p !== stracePid);
const rootPid = stracePid;
console.error(`strace root pid ${rootPid}; settling ${SETTLE_S}s`);
await Bun.sleep(SETTLE_S * 1000);

const snap = async () =>
  Promise.all(pages.map((p) => p.evaluate(() => JSON.parse(JSON.stringify((window as any).__setItemStats ?? {})))));
const frames0 = frames.map((f) => ({ ...f }));
const st0 = await snap();
const io0 = readIo(chromeTree());
const sz0 = sizes(profile);
const t0 = Date.now() / 1000;
console.error(`measuring ${MEASURE_S}s from ${t0}`);
await Bun.sleep(MEASURE_S * 1000);
const t1 = Date.now() / 1000;
const io1 = readIo(chromeTree());
const st1 = await snap();
const sz1 = sizes(profile);
const idb = await Promise.all(pages.map((p) => p.evaluate(() => (window as any).__idbOpens)));
const cacheKeys = await pages[0]?.evaluate(() =>
  typeof caches === "undefined" ? "n/a" : caches.keys().catch(() => []),
);
await context.close();

const hours = (t1 - t0) / 3600;
const mbh = (b: number) => (b / 1e6 / hours).toFixed(3);
let wb = 0;
let wc = 0;
const byType: Record<string, { wb: number; wc: number }> = {};
for (const [pid, a] of io1) {
  const b = io0.get(pid) ?? { write_bytes: 0, wchar: 0 };
  const d = { wb: a.write_bytes - b.write_bytes, wc: a.wchar - b.wchar };
  wb += d.wb;
  wc += d.wc;
  const t = (byType[a.comm] ??= { wb: 0, wc: 0 });
  t.wb += d.wb;
  t.wc += d.wc;
}
const lines: string[] = [];
lines.push(`window ${(t1 - t0).toFixed(0)}s, ${pages.length} pages, ${io1.size} procs (started-before-window only)`);
lines.push(`proc io: write_bytes ${mbh(wb)} MB/h, wchar ${mbh(wc)} MB/h`);
for (const [t, d] of Object.entries(byType))
  lines.push(`  ${t}: write_bytes ${mbh(d.wb)} MB/h wchar ${mbh(d.wc)} MB/h`);

// strace: bytes per file in the window (return value of each write).
const perFile = new Map<string, { bytes: number; calls: number }>();
const re = /^(\d+)\s+([\d.]+)\s+(write|pwrite64|writev|pwritev2?)\((\d+)<([^>]*)>.*\)\s+=\s+(\d+)/;
for (const l of straceLines()) {
  const m = re.exec(l);
  if (!m) continue;
  const ts = Number(m[2]);
  if (ts < t0 || ts > t1) continue;
  const f = m[5].startsWith(profile) ? `profile/${path.relative(profile, m[5])}` : m[5].replace(/\d+/g, "N");
  const e = perFile.get(f) ?? { bytes: 0, calls: 0 };
  e.bytes += Number(m[6]);
  e.calls++;
  perFile.set(f, e);
}
const files = [...perFile].sort((a, b) => b[1].bytes - a[1].bytes);
lines.push(
  `strace writes, profile files: ${mbh(files.filter(([f]) => f.startsWith("profile/")).reduce((s, [, e]) => s + e.bytes, 0))} MB/h`,
);
for (const [f, e] of files.filter(([f]) => f.startsWith("profile/")).slice(0, 15))
  lines.push(`  ${f}: ${e.bytes} B, ${e.calls} writes`);
lines.push(`strace writes, non-profile fds (pipes/sockets/other), top 8:`);
for (const [f, e] of files.filter(([f]) => !f.startsWith("profile/")).slice(0, 8))
  lines.push(`  ${f}: ${e.bytes} B, ${e.calls} writes`);

lines.push(`profile size deltas (top 10):`);
const deltas = [...new Set([...sz0.keys(), ...sz1.keys()])].map(
  (k) => [k, (sz1.get(k) ?? 0) - (sz0.get(k) ?? 0)] as const,
);
for (const [k, d] of deltas
  .filter(([, d]) => d !== 0)
  .sort((a, b) => Math.abs(b[1]) - Math.abs(a[1]))
  .slice(0, 10))
  lines.push(`  ${k}: ${d} B`);

const keyAgg = new Map<string, { calls: number; bytes: number; changed: number }>();
st1.forEach((s, i) => {
  for (const [k, v] of Object.entries(s as Record<string, { calls: number; bytes: number; changed: number }>)) {
    const b = (st0[i] as any)[k] ?? { calls: 0, bytes: 0, changed: 0 };
    const kk = k.replace(/view\.[^:]+$/, "view.*").replace(/http[^ ]*/, "<href>");
    const e = keyAgg.get(kk) ?? { calls: 0, bytes: 0, changed: 0 };
    e.calls += v.calls - b.calls;
    e.bytes += v.bytes - b.bytes;
    e.changed += v.changed - b.changed;
    keyAgg.set(kk, e);
  }
});
lines.push(`setItem in window (all pages):`);
for (const [k, e] of [...keyAgg].sort((a, b) => b[1].bytes - a[1].bytes))
  lines.push(`  ${k}: ${e.calls} calls, ${e.changed} changed, ${e.bytes} B (${mbh(e.bytes)} MB/h)`);

const methodAgg: Record<string, number> = {};
frames.forEach((f, i) => {
  for (const [k, v] of Object.entries(f)) methodAgg[k] = (methodAgg[k] ?? 0) + v - (frames0[i][k] ?? 0);
});
const mins = (t1 - t0) / 60;
lines.push(`ws frames received per minute per page:`);
for (const [k, v] of Object.entries(methodAgg).sort((a, b) => b[1] - a[1]))
  if (v) lines.push(`  ${k}: ${(v / mins / pages.length).toFixed(2)}`);
lines.push(
  `indexedDB.open names: ${JSON.stringify([...new Set(idb.flat())])}; cache keys: ${JSON.stringify(cacheKeys)}`,
);
const report = lines.join("\n");
fs.writeFileSync(path.join(OUT, "report.txt"), report + "\n");
console.log(report);
