import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { type Server, type Socket, createServer } from "node:net";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import { claudeProjectDir } from "../packages/client/src/move-git.ts";
import { AcpmuxSocket, DaemonAway, type LocalChats } from "../apps/cmux-bridge/src/acpmux.ts";
import { type MoveDeps, MoveRegistry, holdMoved, toCloud } from "../apps/cmux-bridge/src/moves.ts";

// The daemon was away when a chat should go on here: nobody heard it, and the chat stayed held for Cloud for as long as
// the bridge lived. Now the bridge asks again, on a clock of the test's own.

const ends: (() => void)[] = [];
afterEach(() => ends.splice(0).forEach((end) => end()));

/** A bridge whose daemon is away for the first `away` calls of `resume`, then says `answer`. */
function bridge(away: number, answer: () => void = () => {}) {
  const dir = mkdtempSync("/tmp/cmux-let-go-");
  ends.push(() => rmSync(dir, { recursive: true, force: true }));
  // A chat moves only with its saved conversation, so this one has one in this test's own home.
  mkdirSync(claudeProjectDir(dir, "/tmp"), { recursive: true });
  writeFileSync(join(claudeProjectDir(dir, "/tmp"), "a.jsonl"), "{}\n");
  const calls: unknown[] = [];
  const pauses: number[] = [];
  const log: string[] = [];
  let paused = () => {};
  const local = {
    get: async (sessionId: string) => ({ sessionId, harness: "claude", agent: "claude", agentSessionId: "a", cwd: "/tmp", working: false }),
    stop: async (_: string, o?: { cloud?: { move?: string } }) => {
      calls.push({ stop: o?.cloud?.move });
      throw new DaemonAway("closed");
    },
    resume: async (_: string, o?: object) => {
      calls.push(o);
      if (away-- > 0) throw new DaemonAway("not reachable");
      answer();
    },
  } as unknown as LocalChats;
  const client = { call: async (_: string, path: string) => (path.endsWith("/ready") ? { machineId: "m_1" } : { chat: { id: "mv_s1", policy: "cloud" } }) } as unknown as CloudClient;
  const registry = new MoveRegistry(join(dir, "moves.json"));
  const deps: MoveDeps = {
    client, registry, local, home: dir, hostId: "host", log: (l) => log.push(l),
    pause: async (ms) => {
      pauses.push(ms);
      paused();
    },
  };
  const settled = async () => {
    for (let i = 0; i < 200; i++) await Promise.resolve();
  };
  return { calls, pauses, log, registry, deps, settled, onPause: (f: () => void) => (paused = f) };
}

const home = { chatId: "mv_s1", agent: "claude", agentSessionId: "a", cwd: "/tmp", local: "s1", threadId: "th_1", policy: "cloud", place: "local", held: true, updatedAt: 0 } as const;

test("a failed move the daemon did not hear of is given up once it is back, after pauses of up to a minute", async () => {
  const b = bridge(9);
  await expect(toCloud(b.deps, "s1")).rejects.toThrow("closed");
  await b.settled();
  expect(b.pauses).toEqual([1, 2, 4, 8, 16, 32, 60, 60, 60].map((s) => s * 1000));
  const move = (b.calls[0] as { stop: string }).stop;
  expect(move).toBeString();
  // By its own name each time, so it never lets go of another move.
  expect(b.calls.slice(1)).toEqual([{ move }, ...Array(9).fill({ move, once: true })]);
});

test("a daemon that answers is not asked again, whatever it says", async () => {
  const b = bridge(2, () => {
    throw new Error("chat.in_cloud: another process is moving this chat");
  });
  await expect(toCloud(b.deps, "s1")).rejects.toThrow("closed");
  await b.settled();
  expect(b.pauses).toEqual([1000, 2000]);
  expect(b.log.at(-1)).toContain("another process");
  const heard = bridge(0);
  await expect(toCloud(heard.deps, "s1")).rejects.toThrow("closed");
  await heard.settled();
  expect(heard.pauses).toEqual([]);
});

test("a chat that is home goes on once the daemon is back, and is not held any more", async () => {
  const b = bridge(3);
  b.registry.put({ ...home });
  await holdMoved(b.deps);
  await b.settled();
  expect(b.pauses).toEqual([1000, 2000, 4000]);
  expect(b.registry.find("s1")?.held).toBe(false);
});

test("a chat that left again meanwhile is not let go", async () => {
  const b = bridge(5);
  b.registry.put({ ...home });
  b.onPause(() => b.pauses.length === 2 && b.registry.put({ ...home, place: "cloud" }));
  await holdMoved(b.deps);
  await b.settled();
  expect(b.pauses).toEqual([1000, 2000]);
  expect(b.calls).toEqual([{}, { once: true }]);
});

test("the socket says that the daemon is away, and a new one is heard whole", async () => {
  const dir = mkdtempSync("/tmp/cmux-let-go-");
  const path = join(dir, "d.sock");
  const local = new AcpmuxSocket(path);
  await expect(local.resume("s1", { once: true })).rejects.toBeInstanceOf(DaemonAway);

  // The first daemon goes in the middle of its answer.
  let whole = false;
  const socks = new Set<Socket>();
  const server: Server = createServer((sock) => {
    socks.add(sock);
    sock.on("data", (d) => {
      for (const line of d.toString().trim().split("\n")) {
        const m = JSON.parse(line) as { id: number; method: string };
        const answer = `${JSON.stringify({ jsonrpc: "2.0", id: m.id, result: {} })}\n`;
        if (whole || m.method === "initialize") sock.write(answer);
        else sock.write(answer.slice(0, 9), () => sock.destroy());
      }
    });
  });
  await new Promise<void>((up) => server.listen(path, up));
  ends.push(() => {
    local.close();
    socks.forEach((s) => s.destroy());
    server.close();
    rmSync(dir, { recursive: true, force: true });
  });
  await expect(local.resume("s1", { once: true })).rejects.toBeInstanceOf(DaemonAway);
  whole = true;
  await local.resume("s1", { once: true });
});
