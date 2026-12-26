// A host brings a new version of this agent to a machine that is in use. It used to put the new one in this one's place
// and end this one at once: at a wake, with somebody waiting, or in the middle of an answer. Now the host lays the new
// one beside it, whole and checked (`next/`, `.ok` last), and leaves this process alone. This process ends by itself
// when nothing would be lost with it, and the service's launcher starts what lies in `next/`.
//
// Only under a launcher that does so (`CLOUD_TS_ROOM=1`). What it and this process say to each other, all beside the
// boot file:
//   .makes-room  this process and its protocol (`offerRoom`)
//   next/.ok     a next agent lies here, since this file's time
//   .trial       the running agent is a new one that no control plane has answered yet. It is removed at the first
//                answer. One that ends by itself, or is not answered in 30 s, makes the launcher go back to the agent
//                before
//   .went-back   it went back from this build, which was not answered, and laid it in `next/` again
//   .strikes     how often that was the build's own fault (`judge`)
//   .refused     a build that is not tried again: it ended by itself (the launcher's word), or it had STRIKES

import { existsSync, readdirSync, readFileSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PROTOCOL_VERSION } from "@cloud-ts/protocol";

/** How long nothing must have happened here. */
const QUIET_MS = Number(process.env.CLOUD_TS_ROOM_QUIET_MS ?? 10_000);
/** How long a forgotten terminal or a command left running may keep the next agent waiting. */
const OVERDUE_MS = Number(process.env.CLOUD_TS_ROOM_OVERDUE_MS ?? 24 * 60 * 60_000);

const read = (path: string) => {
  try {
    return readFileSync(path, "utf8").trim();
  } catch {
    return undefined;
  }
};
const remove = (path: string) => {
  try {
    unlinkSync(path);
  } catch {}
};

/**
 * Says beside the boot file that this process makes room by itself, and which protocol it speaks: the host replaces an
 * agent at once only when it left no such word, or speaks another protocol than the host. False: it could not be said.
 */
export function offerRoom(dir: string): boolean {
  try {
    writeFileSync(join(dir, ".makes-room"), `${process.pid} ${PROTOCOL_VERSION}\n`);
    return true;
  } catch {
    return false;
  }
}

/** How long a next agent has lain in `dir`; undefined: none does. */
export function nextWaits(dir: string): number | undefined {
  try {
    return Math.max(0, Date.now() - statSync(join(dir, "next", ".ok")).mtimeMs);
  } catch {
    return undefined;
  }
}

/** Whether the next agent has waited so long that this one gives way at a wake, whatever is open on the machine. */
export const overdue = (dir: string): boolean => (nextWaits(dir) ?? 0) > OVERDUE_MS;

/** The build the launcher went back from, by the first letters of its hash. */
export function refusedBuild(dir: string): string | undefined {
  return /^[0-9a-f]{12}/.exec(read(join(dir, ".refused")) ?? "")?.[0];
}

/** How often a build may go unanswered where the agent before it is answered. */
const STRIKES = 3;
/** The agent before is answered this soon after its start, or its control plane was away for the new one too. */
const SOON_MS = 30_000;
/** How long after going back the next try waits. */
const AGAIN_MS = Number(process.env.CLOUD_TS_ROOM_AGAIN_MS ?? 10 * 60_000);

/**
 * A control plane has answered this agent, `upMs` after its start. A new one is kept. The one before it, back again,
 * says whose fault that was: answered at once, it was the new one's, and STRIKES of those refuse the build. Answered
 * late, nobody got through (a deploy, a network that came late), and the build is tried again as if nothing had been.
 */
export function judge(dir: string, upMs: number) {
  if (existsSync(join(dir, ".trial"))) {
    for (const f of [".trial", ".went-back", ".strikes", ".refused"]) remove(join(dir, f));
    return;
  }
  const build = read(join(dir, ".went-back"));
  if (!build) return;
  remove(join(dir, ".went-back"));
  if (upMs > SOON_MS) return;
  const [struck, n] = (read(join(dir, ".strikes")) ?? "").split(" ");
  const strikes = struck === build ? Number(n) + 1 : 1;
  try {
    if (strikes < STRIKES) return writeFileSync(join(dir, ".strikes"), `${build} ${strikes}\n`);
    writeFileSync(join(dir, ".refused"), `${build}\n`);
  } catch {
    return; // a full disk: judged another time
  }
  remove(join(dir, ".strikes"));
  remove(join(dir, "next", ".ok"));
}

/** Calls `leave` once a next agent lies in `dir` and nothing has been under way for QUIET_MS; again later if it stays. */
export function watchRoom(dir: string, o: { busy(): boolean; lastUse(): number; leave(): Promise<void> }) {
  // Went back a moment ago: this start is that, and the next try waits.
  const from = performance.now() + (existsSync(join(dir, ".went-back")) ? AGAIN_MS : 0);
  let leaving = false;
  setInterval(() => {
    if (leaving || performance.now() < from || performance.now() - o.lastUse() < QUIET_MS || nextWaits(dir) === undefined || o.busy() || commandUnder(process.pid)) return;
    leaving = true;
    void o.leave().finally(() => (leaving = false));
  }, Math.min(1_000, QUIET_MS)).unref?.();
}

const SHELLS = new Set(["sh", "bash", "dash", "zsh", "fish"]);
/**
 * Whether a command runs under process `root`: one an agent left in the background after its turn (a server, a long
 * build) ends with this process. The harnesses start each in a shell. A shell of npm's holds a program that npm runs,
 * such as a tool server of the harness, which starts again with it.
 */
export function commandUnder(root: number, proc = "/proc"): boolean {
  const all = new Map<number, { name: string; parent: number }>();
  let pids: string[];
  try {
    pids = readdirSync(proc).filter((p) => /^\d+$/.test(p));
  } catch {
    return false; // no /proc: not a Cloud machine
  }
  for (const p of pids)
    try {
      const s = readFileSync(join(proc, p, "stat"), "utf8");
      const end = s.lastIndexOf(")"); // a name may hold spaces and brackets
      all.set(Number(p), { name: s.slice(s.indexOf("(") + 1, end), parent: Number(s.slice(end + 2).split(" ")[1]) });
    } catch {} // gone meanwhile
  const under = (pid: number) => {
    for (let at = all.get(pid)?.parent, n = 0; at && n < 64; at = all.get(at)?.parent, n++) if (at === root) return true;
    return false;
  };
  for (const [pid, p] of all) if (SHELLS.has(p.name) && !all.get(p.parent)?.name.startsWith("npm") && under(pid)) return true;
  return false;
}
