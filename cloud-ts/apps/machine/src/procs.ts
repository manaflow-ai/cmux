// Which commands still run that a chat, a terminal or an exec here started, and that nobody waits for: a dev server, a
// long build. The agent does not make room for its successor while one does (room.ts).
//
// A shell above it tells nothing: `bash -lc "node server.js"` puts node in the shell's own place. So it is the other
// way round. What belongs to a chat's harness is known from before its first prompt: the harness, and the tool servers
// it starts with. Everything else that this process started, directly or not, is a command. A tool server that comes
// up later is taken for one too: that only makes the next agent wait.
//
// A process is this one's by its parents, or by a mark in its environment, which one started with `nohup … &` or
// `setsid` still has when its parent is gone.

import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

const VAR = "CLOUD_TS_UNDER";
type Proc = { pid: number; parent: number; name: string; key: string };
let mark: string | undefined;
/** The harnesses with a prompt behind them, and what each had started before it. */
const own = new Set<string>();
/** The harnesses with no prompt yet: all under them is theirs. */
const unasked = new Map<string, number>();
let harnesses = 0;

/** Marks all that this process starts from here on. */
export function markProcesses() {
  mark = `${process.pid}.${Date.now().toString(36)}`;
  process.env[VAR] = mark;
}

function all(): Map<number, Proc> {
  const out = new Map<number, Proc>();
  let pids: string[] = [];
  try {
    pids = readdirSync("/proc").filter((p) => /^\d+$/.test(p));
  } catch {} // no /proc: not a Cloud machine
  for (const p of pids)
    try {
      const s = readFileSync(join("/proc", p, "stat"), "utf8");
      const end = s.lastIndexOf(")"); // a name may hold spaces and brackets
      const f = s.slice(end + 2).split(" ");
      // With its start time: a number is used again.
      if (f[0] !== "Z") out.set(Number(p), { pid: Number(p), parent: Number(f[1]), name: s.slice(s.indexOf("(") + 1, end), key: `${p}:${f[19]}` });
    } catch {} // gone meanwhile
  return out;
}
function* above(p: Proc, procs: Map<number, Proc>) {
  for (let at = procs.get(p.parent), n = 0; at && n < 64; at = procs.get(at.parent), n++) yield at;
}
const markOf = (p: Proc): string | undefined => {
  try {
    return readFileSync(`/proc/${p.pid}/environ`, "latin1").split("\0").find((v) => v.startsWith(`${VAR}=`))?.slice(VAR.length + 1);
  } catch {
    return undefined; // gone, or another user's
  }
};
const inHarness = (p: Proc, procs: Map<number, Proc>, its: string, root: number) => p.pid === root || [...above(p, procs)].some((a) => a.pid === root) || markOf(p) === its;

/** A harness about to be started: what to add to its environment, and when to say what. */
export function harnessProcess() {
  if (!mark) return { env: {}, started() {}, asked() {}, ended() {} };
  const its = `${mark}/${++harnesses}`;
  return {
    env: { [VAR]: its },
    started: (pid: number) => void unasked.set(its, pid),
    /** Before a prompt goes to it. */
    asked() {
      const root = unasked.get(its);
      if (root === undefined) return;
      unasked.delete(its);
      const procs = all();
      for (const p of procs.values()) if (inHarness(p, procs, its, root)) own.add(p.key);
    },
    ended: () => void unasked.delete(its),
  };
}

/** The names of the commands that still run. */
export function commandsLeft(): string[] {
  if (!mark) return [];
  const procs = all();
  const keys = new Set([...procs.values()].map((p) => p.key));
  for (const k of own) if (!keys.has(k)) own.delete(k);
  const left: string[] = [];
  for (const p of procs.values()) {
    if (p.pid === process.pid || own.has(p.key)) continue;
    const parents = [...above(p, procs)];
    const its = markOf(p);
    if (!parents.some((a) => a.pid === process.pid) && its !== mark && !its?.startsWith(`${mark}/`)) continue;
    // npm and uv start a tool server some time after they were started themselves.
    if (parents.some((a) => own.has(a.key) && /^(npm|npx|uv)/.test(a.name))) continue;
    if ([...unasked].some(([m, root]) => inHarness(p, procs, m, root))) continue;
    left.push(p.name);
  }
  return left;
}
