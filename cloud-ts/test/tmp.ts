import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Temp folders for tests. Every test (or test file) makes its own with `tempDir` and removes
// it with `removeDir` in afterAll/afterEach, after the control plane and the processes that
// use it are stopped. Nothing is left behind in the temp folder.

const made = new Set<string>();

/**
 * A new, empty folder `<tmp>/cloud-ts-<name>-XXXXXX`. Symlinks in the path are not resolved.
 * `short` puts it straight under /tmp, for a test whose unix socket lives inside: a socket
 * path is limited to about 104 bytes and the per-user temp folder can use most of that.
 */
export function tempDir(name: string, o: { short?: boolean } = {}): string {
  const dir = mkdtempSync(join(o.short ? "/tmp" : tmpdir(), `cloud-ts-${name}-`));
  made.add(dir);
  return dir;
}

/** Removes folders (or files), with all they hold. Missing ones are fine. */
export function removeDir(...dirs: (string | undefined)[]) {
  for (const d of dirs) {
    if (!d) continue;
    rmSync(d, { recursive: true, force: true });
  }
}

// A last sweep, of everything made: for a run that was cut short before its afterAll (a failed
// beforeAll, a bail), and for a folder a stopping child process wrote into after it was removed.
process.on("exit", () => removeDir(...made));
