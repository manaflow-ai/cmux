import { stat } from "node:fs/promises";
import { isAbsolute, join, resolve } from "node:path";

/** How long an async `stat` on one candidate folder may take before it is passed over (e.g. a stalled projection). */
export const TERM_CWD_TIMEOUT_MS = 2_000;

function candidatePath(home: string, w: string): string {
  return w === "~" ? home : w.startsWith("~/") ? join(home, w.slice(2)) : isAbsolute(w) ? w : join(home, w);
}

/**
 * Where a terminal opens: the first of `wanted` that is a folder on this machine, else `home`.
 *
 * A chat's terminal names the places its agent works, most certain first (the live session's folder, the one
 * remembered on disk, the one the control plane knows). One that is gone (a projection not mounted again yet) is
 * passed over: a shell at home is better than no shell.
 *
 * Asked with the promise form: a chat's projected folder is served by this process (ext/projection-nfs4.ts), and a
 * synchronous stat of it waited on this process's own thread until the mount gave up (cmux#76271).
 */
export async function termCwd(home: string, wanted: readonly (string | null | undefined)[]): Promise<string> {
  for (const w of wanted) {
    if (!w) continue;
    const p = candidatePath(home, w);
    try {
      if ((await stat(p)).isDirectory()) return resolve(p);
    } catch {
      // not there: the next one
    }
  }
  return home;
}

/**
 * Async counterpart of `termCwd` for the machine agent: a projected folder's loopback NFSv4 server runs on this same
 * Bun event loop, so synchronous `statSync` on an expired directory cache deadlocks the agent until the NFS soft
 * timeout (~60-90 s). Running `stat` off the event loop with a bounded wait keeps the NFS server responsive and falls
 * back to `home` if the projection's host computer is offline.
 */
export async function resolveTermCwd(
  home: string,
  wanted: readonly (string | null | undefined)[],
  o: { timeoutMs?: number; stat?: (p: string) => Promise<{ isDirectory(): boolean }> } = {},
): Promise<string> {
  const limit = o.timeoutMs ?? TERM_CWD_TIMEOUT_MS;
  const check = o.stat ?? ((p: string) => stat(p));
  for (const w of wanted) {
    if (!w) continue;
    const p = candidatePath(home, w);
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const st = await Promise.race([
        check(p).catch(() => null),
        new Promise<null>((r) => {
          timer = setTimeout(() => r(null), limit);
          timer.unref?.();
        }),
      ]);
      if (st?.isDirectory()) return resolve(p);
    } catch {
      // not there: the next one
    } finally {
      clearTimeout(timer);
    }
  }
  return home;
}
