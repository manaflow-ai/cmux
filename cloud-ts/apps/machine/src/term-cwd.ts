import { stat } from "node:fs/promises";
import { isAbsolute, join, resolve } from "node:path";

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
    const p = w === "~" ? home : w.startsWith("~/") ? join(home, w.slice(2)) : isAbsolute(w) ? w : join(home, w);
    try {
      if ((await stat(p)).isDirectory()) return resolve(p);
    } catch {
      // not there: the next one
    }
  }
  return home;
}
