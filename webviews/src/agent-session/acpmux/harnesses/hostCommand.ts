// One install or update command run in place on the app host (`shell.run`, then `shell.read` until
// it ends): the Harnesses page's Install… and Update, and the model picker's pick of a model whose
// harness this Mac does not have yet (harnessSetup.ts). Nothing opens a terminal.
import { cleanShellOutput } from "../shell/shellRuns";

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;
type HostRead = { output?: string; next?: number; exit?: { code?: number; signal?: number } };

/// Output kept to find the last line.
const TAIL = 4096;
const ALWAYS_ALIVE = () => true;
const NOOP = () => undefined;
const EMPTY_OPTS: { cwd?: string; onLine?(line: string): void; alive?(): boolean } = {};

function trimSlice(text: string, start: number, end: number): string | undefined {
  let lo = start;
  let hi = end;
  while (lo < hi) {
    const c = text.charCodeAt(lo);
    if (c === 32 || (c >= 9 && c <= 13)) {
      lo += 1;
    } else if (c >= 128) {
      const trimmed = text.slice(lo, hi).trim();
      return trimmed.length > 0 ? trimmed : undefined;
    } else {
      break;
    }
  }
  if (lo >= hi) return undefined;
  while (hi > lo) {
    const c = text.charCodeAt(hi - 1);
    if (c === 32 || (c >= 9 && c <= 13)) {
      hi -= 1;
    } else if (c >= 128) {
      const trimmed = text.slice(lo, hi).trim();
      return trimmed.length > 0 ? trimmed : undefined;
    } else {
      break;
    }
  }
  return text.slice(lo, hi);
}

/// The last non-empty line of a command's output, escape sequences removed.
export const lastLine = (text: string): string | undefined => {
  if (!text) return undefined;
  // CSI and single-character ESC sequences never span newlines; only OSC (`\u001b]`) can.
  if (!text.includes("\u001b]")) {
    const hasEsc = text.includes("\u001b");
    const hasCr = text.includes("\r");
    let end = text.length;
    while (end > 0) {
      const nl = text.lastIndexOf("\n", end - 1);
      let start = nl + 1;
      let lineEnd = end;
      if (hasEsc) {
        const rawLine =
          hasCr && end < text.length && lineEnd > start && text.charCodeAt(lineEnd - 1) === 13
            ? text.slice(start, lineEnd - 1)
            : text.slice(start, lineEnd);
        const cleanedLine = cleanShellOutput(rawLine);
        const line = trimSlice(cleanedLine, 0, cleanedLine.length);
        if (line !== undefined) return line;
        end = nl;
        continue;
      }
      if (hasCr) {
        if (end < text.length && lineEnd > start && text.charCodeAt(lineEnd - 1) === 13) {
          lineEnd -= 1;
        }
        if (lineEnd > start) {
          const cr = text.lastIndexOf("\r", lineEnd - 1);
          if (cr >= start) start = cr + 1;
        }
      }
      const line = trimSlice(text, start, lineEnd);
      if (line !== undefined) return line;
      end = nl;
    }
    return undefined;
  }
  const cleaned = cleanShellOutput(text);
  let end = cleaned.length;
  while (end > 0) {
    const nl = cleaned.lastIndexOf("\n", end - 1);
    const line = trimSlice(cleaned, nl + 1, end);
    if (line !== undefined) return line;
    end = nl;
  }
  return undefined;
};

/// A command that exited with a failure; `line` is its last output line, when it printed one.
export class HostCommandFailed extends Error {
  constructor(readonly line: string | undefined) {
    super(line ?? "command failed");
  }
}

/// Runs `command` in the user's login shell on the host, in `cwd`, and reads it to its end.
/// `onLine` gets its last output line whenever it changes. When `alive()` turns false (the page or
/// the pick that started it went away) the command is stopped and this resolves `"stopped"`.
/// Resolves `"done"` on exit 0; rejects with ``HostCommandFailed`` on another exit, and with the
/// host's error when it refused (the host runs a command only on the person's gesture).
export async function runHostCommand(
  native: Native,
  command: string,
  { cwd, onLine, alive = ALWAYS_ALIVE }: { cwd?: string; onLine?(line: string): void; alive?(): boolean } = EMPTY_OPTS,
): Promise<"done" | "stopped"> {
  const started = (await native("shell.run", cwd ? { command, cwd } : { command })) as { id: string };
  let after = 0;
  let tail = "";
  for (;;) {
    const read = (await native("shell.read", { id: started.id, after })) as HostRead;
    if (!alive()) {
      if (!read.exit) void native("shell.stop", { id: started.id }).catch(NOOP);
      return "stopped";
    }
    after = read.next ?? after;
    if (read.output) {
      tail = (tail + read.output).slice(-TAIL);
      const line = lastLine(tail);
      if (line) onLine?.(line);
    }
    if (read.exit) {
      if (read.exit.code !== 0) throw new HostCommandFailed(lastLine(tail));
      return "done";
    }
  }
}
