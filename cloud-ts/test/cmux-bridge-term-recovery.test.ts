import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ToControl } from "@cloud-ts/protocol";
import { SessionStore } from "../apps/cmux-bridge/src/state.ts";
import { runTerm, TERM_REJOIN_MS } from "../apps/cmux-bridge/src/term.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { KEPT_MAX, TYPING_NOTES } from "../packages/client/src/typing.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// One saved chat, two real PTYs. Only the viewer connection goes away. No host sleep or process checkpoint.
const dir = tempDir("term-recovery");
const cwd = join(dir, "chat");
const token = "local-recovery";
let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
let threadId: string;
let machineId: string;

async function until(what: string, ready: () => boolean) {
  for (const end = Date.now() + 15_000; !ready(); await Bun.sleep(10)) {
    if (Date.now() > end) throw new Error(`Timed out waiting for ${what}`);
  }
}

function alive(pid: number) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

beforeAll(async () => {
  mkdirSync(cwd);
  app = await start({ port: 0, dataDir: dir, env: {}, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: token });
  client = new CloudClient({ baseUrl: app.url, token });
  const { thread } = await client.call<{ thread: { id: string } }>("POST", "/v1/threads", { agent: "echo", prompt: "ok", cwd });
  threadId = thread.id;
  await until("the echo turn", () => app.control.events(threadId, 0).some((e) => e.ev.t === "turn_end"));
  machineId = app.control.getThread(threadId)!.machineId!;
  // No echo, prompts or newline translation in the measured bytes. The file gates the producer, not the viewer.
  writeFileSync(join(cwd, "produce"), `set -e
stty -echo -opost
echo "$$" >> "$1.starts"
echo "ready:$1:$$"
while [ ! -f "$1.go" ]; do sleep 0.02; done
awk -v id="$1" 'BEGIN { for (i=0;i<262144;i++) printf "%s%07d", id, i }'
if [ "$1" = B ]; then printf "!"; fi
while read -r line; do
  [ "$line" != quit ] || exit 7
  if [ "$line" = again ]; then
    echo armed
    while [ ! -f again.go ]; do sleep 0.02; done
  fi
  echo "$1:$$:$line:$(stty size)"
done
`);
}, 60_000);

afterAll(() => {
  app?.stop();
  removeDir(dir);
});

// As in the bridge's term command. Keep the LiveSocket and pause its redial until the output has reached Control.
function pane(id: string) {
  const termId = `t_recover_${id}`;
  let screen = "";
  let size = { cols: 80, rows: 24 };
  const exits: number[] = [];
  const errors: string[] = [];
  let socket: WebSocket;
  let offline = false;
  let redial: (() => void) | undefined;
  const live = client.live(
    (m) => run.message(m),
    (state) => {
      offline = state === "closed";
      run.socket(state);
    },
    {
      socket: (url) => (socket = new WebSocket(url)),
      onSilent: (silent) => run.silent(silent),
      after(ms, fn) {
        if (offline) {
          redial = fn;
          return () => {
            redial = undefined;
          };
        }
        const t = setTimeout(fn, ms);
        return () => clearTimeout(t);
      },
    },
  );
  const run = runTerm({
    machineId,
    threadId,
    newTermId: () => termId,
    run: `exec /bin/sh ./produce ${id}`,
    send(m) {
      live.send(m);
      if (m.op === "term.input" || m.op === "term.open") live.expect();
    },
    io: { tty: false, size: () => size, out: (d) => (screen += Buffer.from(d).toString()), err: (s) => errors.push(s), exit: (c) => exits.push(c) },
  });
  return {
    termId,
    exits,
    errors,
    text: () => screen,
    type: (line: string) => run.input(Buffer.from(line + "\n")),
    async drop() {
      const owner = app.control.termOwner(termId);
      socket.close();
      await until("viewer detached", () => !!redial && !!app.control.termOwner(termId) && app.control.termOwner(termId) !== owner);
    },
    reconnect(cols: number) {
      size = { cols, rows: 40 };
      run.resize();
      const open = redial!;
      redial = undefined;
      open();
    },
    close() {
      app.control.termClose(termId);
      live.close();
    },
  };
}

test("two live shells print through a viewer outage: 2 MiB returns exactly once, one extra byte requires a redraw", async () => {
  const a = pane("A");
  const b = pane("B");
  const panes = [a, b];
  try {
    await until("both producers", () => panes.every((p) => /ready:[AB]:\d+\n$/.test(p.text())));
    const pids = panes.map((p) => Number(p.text().match(/ready:[AB]:(\d+)\n$/)![1]));
    expect(new Set(pids).size).toBe(2);
    await Promise.all(panes.map((p) => p.drop()));
    const starts = panes.map((p) => app.control.termOut(p.termId)!);
    const before = panes.map((p) => p.text());
    for (const id of ["A", "B"]) writeFileSync(join(cwd, id + ".go"), "");
    await until("both bursts at Control", () => panes.every((p, i) => app.control.termOut(p.termId)?.[1] === starts[i]![1] + (2 << 20) + i));
    expect(panes.map((p) => p.text())).toEqual(before);
    // Queue both before either reconnects. Swapping destinations must be observable even if both run once.
    a.type("queuedA");
    b.type("queuedB");
    for (const [i, p] of panes.entries()) p.reconnect(110 + i);
    await until("queued input", () => panes.every((p) => /:queued[AB]:\d+ \d+\n$/.test(p.text())));
    for (const p of panes) p.type("size");
    await until("resized PTYs", () => panes.every((p) => /:size:\d+ \d+\n$/.test(p.text())));
    const burst = Buffer.alloc(2 << 20);
    for (let at = 0; at < burst.length; at += 8) burst.write("A" + String(at / 8).padStart(7, "0"), at);
    for (const [i, p] of panes.entries()) {
      const id = i ? "B" : "A";
      const pid = pids[i]!;
      expect(readFileSync(join(cwd, id + ".starts"), "utf8")).toBe(pid + "\n");
      expect(app.control.termOut(p.termId)?.[0]).toBe(starts[i]![0]);
      expect(alive(pid)).toBe(true);
      expect(p.errors).toEqual([]);
      const output = p.text().slice(before[i]!.length);
      const expected = i ? "\x1b[H\x1b[2J" : burst.toString();
      expect(output.slice(0, expected.length) === expected).toBe(true);
      expect(output.slice(expected.length)).toMatch(new RegExp(`^${id}:${pid}:queued${id}:\\d+ \\d+\\n${id}:${pid}:size:40 ${110 + i}\\n$`));
    }

    // Drop only A this time. B must remain usable, and A must get only its own new bytes.
    const aEnd = a.text().length;
    const bEnd = b.text().length;
    a.type("again");
    await until("A armed", () => a.text().endsWith("armed\n"));
    const cursor = app.control.termOut(a.termId)![1];
    await a.drop();
    writeFileSync(join(cwd, "again.go"), "");
    b.type("still-here");
    const reply = `A:${pids[0]}:again:40 110\n`;
    const aTail = "armed\n" + reply;
    const bTail = `B:${pids[1]}:still-here:40 111\n`;
    await until("A buffered and B live", () => app.control.termOut(a.termId)?.[1] === cursor + reply.length && b.text().length >= bEnd + bTail.length);
    expect(a.text().slice(aEnd)).toBe("armed\n");
    expect(b.text().slice(bEnd)).toBe(bTail);
    a.reconnect(110);
    await until("A back", () => a.text().length >= aEnd + aTail.length);
    for (const p of panes) p.type("quit");
    await until("both exits", () => panes.every((p) => p.exits.length > 0));
    expect(a.text().slice(aEnd)).toBe(aTail);
    expect(b.text().slice(bEnd)).toBe(bTail);
    expect(panes.map((p) => p.errors)).toEqual([[], []]);
    expect(panes.map((p) => p.exits)).toEqual([[7], [7]]);
    await until("both shells reaped", () => pids.every((pid) => !alive(pid)) && panes.every((p) => !app.control.termOwner(p.termId)));
  } finally {
    for (const p of panes) p.close();
  }
}, 60_000);

test("term --session: closing the tab ends the shell, reopening starts fresh in the same chat, a missing session never opens", async () => {
  const state = join(dir, "state");
  new SessionStore(join(state, "sessions.json")).put("cv2_saved", { threadId, agent: "echo", mode: "default", size: "sm", createdAt: Date.now() });
  const cli = (session: string) => Bun.spawn([process.execPath, join(import.meta.dir, "../apps/cmux-bridge/src/cli.ts"), "term", "--url", app.url, "--session", session], {
    env: { PATH: process.env.PATH, HOME: dir, CMUX_CLOUD_V2_TOKEN: token, CMUX_CLOUD_V2_STATE: state, BUN_OPTIONS: "" },
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
  });
  const missing = cli("cv2_stale");
  try {
    await until("missing session refusal", () => missing.exitCode !== null);
    expect(await missing.exited).toBe(1);
  } finally {
    if (missing.exitCode === null) missing.kill("SIGKILL");
  }
  expect(await new Response(missing.stderr).text()).toContain("a chat that has started");

  const pids = new Set<number>();
  for (const turn of [1, 2]) {
    const proc = cli("cv2_saved");
    let output = "";
    const read = (async () => {
      const reader = proc.stdout.getReader();
      for (;;) {
        const chunk = await reader.read();
        if (chunk.done) return;
        output += Buffer.from(chunk.value).toString();
      }
    })();
    try {
      proc.stdin.write(`test -f ./produce && echo opened-${turn}-$$-end\n`);
      await proc.stdin.flush();
      const mark = new RegExp(`opened-${turn}-(\\d+)-end`);
      await until("the shell in the saved chat's folder", () => mark.test(output));
      const pid = Number(mark.exec(output)![1]);
      expect(alive(pid)).toBe(true);
      pids.add(pid);
      proc.kill("SIGTERM");
      await until("tab exit", () => proc.exitCode !== null);
      expect(await proc.exited).toBe(0);
      await read;
      await until("tab close to reap the shell", () => !alive(pid));
    } finally {
      if (proc.exitCode === null) proc.kill("SIGKILL");
    }
  }
  expect(pids.size).toBe(2);
}, 60_000);

// Drive the bridge's elapsed clock, not the host clock. A day-old connected terminal still has only a short
// redial allowance. Hold input confirmations here so the queue boundaries do not depend on PTY speed.
test("a day-old viewer bounds unconfirmed input and ignores stale and repeated output across a short reconnect", () => {
  const termId = "current";
  const messages: ToControl[] = [];
  const errors: string[] = [];
  const exits: number[] = [];
  let screen = "";
  const run = runTerm({
    machineId,
    newTermId: () => termId,
    send: (m) => messages.push(m),
    io: { tty: false, size: () => ({ cols: 80, rows: 24 }), out: (d) => (screen += Buffer.from(d).toString()), err: (s) => errors.push(s), exit: (code) => exits.push(code) },
  });
  const open = messages[0]!;
  if (open.op !== "term.open" || !open.typed) throw new Error("Expected numbered input");
  const w = open.typed.w;
  const ack = (at: number) => run.message({ op: "term.typed", repeats: true, termId, w, at });
  const data = (offset: number, text: string, id = termId) => run.message({ op: "term.data", termId: id, seq: ["shell", offset], data: Buffer.from(text).toString("base64") });
  run.socket("open");
  ack(0);
  data(0, "abc");
  const hour = 3_600_000;
  const day = 24 * hour;
  for (let h = 1; h <= 24; h++) run.tick(h * hour);
  run.socket("closed");
  run.tick(day + TERM_REJOIN_MS - 1);
  const paste = Buffer.alloc(KEPT_MAX);
  for (let i = 0; i < paste.length; i++) paste[i] = i % 251;
  run.input(paste);
  run.input(Buffer.from("discarded"));
  expect(errors).toEqual([`Cloud terminal: ${TYPING_NOTES.full}`]);
  expect(messages).toEqual([open]);
  run.socket("open");
  expect(messages.at(-1)).toMatchObject({ op: "term.open", termId, has: ["shell", 3] });
  data(3, "wrong", "gone");
  run.message({ op: "term.exit", termId: "gone", code: 1 });
  data(1, "bcdef");
  data(0, "abc");
  data(6, "g");
  expect(screen).toBe("abcdefg");
  const inputs = () => messages.filter((m) => m.op === "term.input");
  const windowBytes = 64 * 1024;
  for (let at = 0; at < KEPT_MAX; at += windowBytes) {
    ack(at);
    expect(inputs().reduce((n, m) => n + Buffer.byteLength(m.data, "base64"), 0)).toBe(at + windowBytes);
  }
  ack(KEPT_MAX);
  run.input(Buffer.from("ok"));
  const sent = Buffer.concat(inputs().map((m) => Buffer.from(m.data, "base64")));
  expect(sent.equals(Buffer.concat([paste, Buffer.from("ok")]))).toBe(true);
  ack(KEPT_MAX + 2);
  expect(exits).toEqual([]);
  run.socket("closed");
  run.tick(day + TERM_REJOIN_MS - 1 + TERM_REJOIN_MS);
  expect(exits).toEqual([1]);
  expect(errors.at(-1)).toContain("connection to the Cloud machine was lost");
  run.socket("open");
  data(7, "too late");
  expect(screen).toBe("abcdefg");
});
