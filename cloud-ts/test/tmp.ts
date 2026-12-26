import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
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

/**
 * Lets go of what is still mounted inside a test's own folder. A machine that shows a folder from the person's computer
 * mounts it for real where it may (Linux, with sudo), and its process leaves the mount behind: the folder is then busy
 * and cannot be removed.
 */
function unmountInside(dir: string) {
  if (process.platform !== "linux" || !made.has(dir)) return;
  const paths = readFileSync("/proc/self/mountinfo", "utf8")
    .split("\n")
    .map((line) => (line.split(" ")[4] ?? "").replace(/\\([0-7]{3})/g, (_, octal) => String.fromCharCode(parseInt(octal, 8))))
    .filter((path) => path.startsWith(`${dir}/`));
  const sudo = process.getuid?.() === 0 ? [] : ["sudo", "-n"];
  // The one mounted last goes first: it may lie on another.
  for (const path of paths.reverse()) {
    const [cmd, ...args] = [...sudo, "umount", "-l", path];
    spawnSync(cmd!, args, { stdio: "ignore", timeout: 10_000 });
  }
}

/** Removes folders (or files), with all they hold. Missing ones are fine. */
export function removeDir(...dirs: (string | undefined)[]) {
  for (const d of dirs) {
    if (!d) continue;
    unmountInside(d);
    rmSync(d, { recursive: true, force: true });
  }
}

// A last sweep, of everything made: for a run that was cut short before its afterAll (a failed
// beforeAll, a bail), and for a folder a stopping child process wrote into after it was removed.
process.on("exit", () => removeDir(...made));
