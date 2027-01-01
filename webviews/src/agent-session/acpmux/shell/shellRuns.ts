/// Shell mode's commands (`!` first in the composer or the new tab field): each runs on the
/// chat's machine in the chat's folder through the host (`shell.run`), its output streams back
/// through `shell.read` (the host answers when there is output or the command ended), and it
/// shows in the transcript as a command block where it ran. Nothing opens a terminal by itself;
/// "Open in terminal" is the block's own action. The next prompt carries a command as a chip the
/// user can remove (`shellAttachment`), filled with its output when the prompt goes.
import type { ComposerAttachment } from "../attachments";
import type { AcpmuxRow } from "../model";

export type ShellRunStatus = "running" | "done" | "failed" | "stopped";

export type ShellRun = {
  /// The page's id (the block's row is `shell-<id>`).
  id: string;
  command: string;
  cwd?: string;
  /// The chat it ran in; unset until a fresh chat gets its session (`claim`).
  sessionId?: string;
  startedAt: number;
  endedAt?: number;
  status: ShellRunStatus;
  exitCode?: number;
  /// What the command printed (stdout and stderr together), escape sequences removed.
  output: string;
  /// The start of the output was dropped to keep the run bounded.
  truncated: boolean;
  /// Why the host did not run it, or lost it.
  error?: string;
  /// Bumped on every change, so the transcript measures the block again.
  version: number;
};

type Native = <T>(method: string, params?: Record<string, unknown>) => Promise<T>;
type HostRead = { output?: string; next?: number; truncated?: boolean; exit?: { code?: number; signal?: string } };

/// The transcript row kind of a command block.
export const SHELL_ROW = "userShell";
/// Raw output kept per run in the page; older output is dropped from the front.
export const MAX_SHELL_OUTPUT = 256 * 1024;
/// What a prompt carries of one command's output: its end, where the errors are.
export const MAX_SHELL_CONTEXT = 16 * 1024;
/// Command chips a prompt holds; an older one goes when another command runs.
export const MAX_SHELL_CHIPS = 3;

const DEFAULT_NOW = () => Date.now();

export class ShellRuns {
  private runs: ShellRun[] = [];
  private byId = new Map<string, ShellRun>();
  private raw = new Map<string, string>();
  private hostIds = new Map<string, string>();
  private stopping = new Set<string>();
  private listeners = new Set<() => void>();

  constructor(
    private readonly callNative: Native,
    private readonly now: () => number = DEFAULT_NOW,
  ) {}

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  /// Every run, oldest first; a new array after each change (useSyncExternalStore).
  snapshot = () => this.runs;

  get(id: string): ShellRun | undefined {
    return this.byId.get(id);
  }

  forSession(sessionId: string | undefined): ShellRun[] {
    const out: ShellRun[] = [];
    for (let i = 0; i < this.runs.length; i += 1) {
      const run = this.runs[i]!;
      if (run.sessionId === sessionId) out.push(run);
    }
    return out;
  }

  /// The chat's newest command still running: the one Ctrl-C stops.
  running(sessionId: string | undefined): ShellRun | undefined {
    for (let i = this.runs.length - 1; i >= 0; i -= 1) {
      const run = this.runs[i]!;
      if (run.sessionId === sessionId && run.status === "running") return run;
    }
    return undefined;
  }

  /// Runs started in a chat that had no session yet join `sessionId`.
  claim(sessionId: string) {
    let changed = false;
    for (let i = 0; i < this.runs.length; i += 1) {
      if (this.runs[i]!.sessionId === undefined) {
        changed = true;
        break;
      }
    }
    if (!changed) return;
    const next: ShellRun[] = [];
    for (let i = 0; i < this.runs.length; i += 1) {
      const run = this.runs[i]!;
      if (run.sessionId === undefined) {
        const claimed = { ...run, sessionId };
        this.byId.set(claimed.id, claimed);
        next.push(claimed);
      } else {
        next.push(run);
      }
    }
    this.runs = next;
    this.emit();
  }

  start(command: string, where: { cwd?: string; sessionId?: string }): ShellRun {
    const run: ShellRun = {
      id: crypto.randomUUID(),
      command,
      startedAt: this.now(),
      status: "running",
      output: "",
      truncated: false,
      version: 1,
    };
    if (where.cwd) run.cwd = where.cwd;
    if (where.sessionId) run.sessionId = where.sessionId;
    this.byId.set(run.id, run);
    this.runs = [...this.runs, run];
    this.emit();
    void this.pump(run.id, command, where.cwd);
    return run;
  }

  /// Attaches an already-started host shell run (e.g. a natively confirmed generative UI
  /// `renderAction.runCommand`) so its output streams into a trusted transcript command block.
  attachHostRun(hostId: string, command: string, where: { cwd?: string; sessionId?: string }): ShellRun {
    const run: ShellRun = {
      id: crypto.randomUUID(),
      command,
      startedAt: this.now(),
      status: "running",
      output: "",
      truncated: false,
      version: 1,
    };
    if (where.cwd) run.cwd = where.cwd;
    if (where.sessionId) run.sessionId = where.sessionId;
    this.byId.set(run.id, run);
    this.runs = [...this.runs, run];
    this.emit();
    void this.pumpHostRun(run.id, hostId);
    return run;
  }

  /// Ctrl-C or the block's Stop: the host interrupts the command's process group.
  stop(id: string) {
    const run = this.get(id);
    if (!run || run.status !== "running") return;
    this.stopping.add(id);
    const hostId = this.hostIds.get(id);
    if (hostId) void this.callNative("shell.stop", { id: hostId }).catch(() => undefined);
  }

  private async pump(id: string, command: string, cwd?: string) {
    try {
      const started = await this.callNative<{ id: string }>("shell.run", cwd ? { command, cwd } : { command });
      await this.pumpHostRun(id, started.id);
    } catch (error) {
      this.update(id, {
        status: "failed",
        error: error instanceof Error ? error.message : String(error),
        endedAt: this.now(),
      });
      this.hostIds.delete(id);
      this.stopping.delete(id);
    }
  }

  private async pumpHostRun(id: string, hostId: string) {
    try {
      this.hostIds.set(id, hostId);
      if (this.stopping.has(id)) void this.callNative("shell.stop", { id: hostId }).catch(() => undefined);
      let after = 0;
      for (;;) {
        const read = await this.callNative<HostRead>("shell.read", { id: hostId, after });
        after = read.next ?? after;
        if (read.output || read.truncated) this.append(id, read.output ?? "", read.truncated === true);
        if (read.exit) {
          const stopped = this.stopping.has(id) && read.exit.code === undefined;
          const code = read.exit.code;
          const patch: Partial<ShellRun> = {
            status: stopped ? "stopped" : code === 0 ? "done" : "failed",
            endedAt: this.now(),
          };
          if (code !== undefined) patch.exitCode = code;
          this.update(id, patch);
          return;
        }
      }
    } catch (error) {
      this.update(id, {
        status: "failed",
        error: error instanceof Error ? error.message : String(error),
        endedAt: this.now(),
      });
    } finally {
      this.hostIds.delete(id);
      this.stopping.delete(id);
    }
  }

  private append(id: string, chunk: string, hostTruncated: boolean) {
    let raw = (this.raw.get(id) ?? "") + chunk;
    let truncated = hostTruncated || (this.get(id)?.truncated ?? false);
    if (raw.length > MAX_SHELL_OUTPUT) {
      const cut = raw.indexOf("\n", raw.length - MAX_SHELL_OUTPUT);
      raw = raw.slice(cut < 0 ? raw.length - MAX_SHELL_OUTPUT : cut + 1);
      truncated = true;
    }
    this.raw.set(id, raw);
    this.update(id, { output: cleanShellOutput(raw), truncated });
  }

  private update(id: string, change: Partial<ShellRun>) {
    const prev = this.byId.get(id);
    if (!prev) return;
    const updated: ShellRun = { ...prev, ...change, version: prev.version + 1 };
    this.byId.set(id, updated);
    const next = this.runs.slice();
    for (let i = 0; i < next.length; i += 1) {
      if (next[i]!.id === id) {
        next[i] = updated;
        break;
      }
    }
    this.runs = next;
    this.emit();
  }

  private emit() {
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    for (const listener of this.listeners) listener();
  }
}

/// Shell mode of a chat's composer: every chat has it, on the machine the chat runs on. The host
/// runs a chat of this Mac's command here, and a Cloud or SSH chat's on that machine, in its folder
/// there (`cwd` is the chat's folder as that machine names it); never one on the other (cx-k21v).
export function composerShell(
  runs: ShellRuns,
  chat: { cwd?: string; sessionId?: string },
): (command: string) => ShellRun {
  return (command) => {
    const where: { cwd?: string; sessionId?: string } = {};
    if (chat.cwd) where.cwd = chat.cwd;
    if (chat.sessionId) where.sessionId = chat.sessionId;
    return runs.start(command, where);
  };
}

// oxlint-disable-next-line no-control-regex
const SHELL_OSC_RE = /\u001b\][^\u0007\u001b]*(?:\u0007|\u001b\\)/g;
// oxlint-disable-next-line no-control-regex
const SHELL_CSI_RE = /\u001b\[[0-?]*[ -/]*[@-~]/g;
// oxlint-disable-next-line no-control-regex
const SHELL_ESC_RE = /\u001b[@-Z\\-_]/g;
const SHELL_CRLF_RE = /\r\n/g;
const TRAILING_NEWLINE_RE = /\n$/;

/// Output as text: CSI and OSC escape sequences removed, and a carriage return (a progress bar)
/// keeps only what the line ended with.
export function cleanShellOutput(raw: string): string {
  let plain = raw;
  if (plain.includes("\u001b")) {
    plain = plain.replace(SHELL_OSC_RE, "").replace(SHELL_CSI_RE, "").replace(SHELL_ESC_RE, "");
  }
  if (!plain.includes("\r")) return plain;
  plain = plain.replace(SHELL_CRLF_RE, "\n");
  if (!plain.includes("\r")) return plain;
  const lines = plain.split("\n");
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    const cr = line.lastIndexOf("\r");
    if (cr >= 0) lines[i] = line.slice(cr + 1);
  }
  return lines.join("\n");
}

/// The chat's rows with each command block placed where it ran. The same array when there are none.
export function withShellRows(rows: AcpmuxRow[], runs: readonly ShellRun[]): AcpmuxRow[] {
  if (runs.length === 0) return rows;
  const extra: AcpmuxRow[] = [];
  for (let i = 0; i < runs.length; i += 1) {
    const run = runs[i]!;
    extra.push({
      id: `shell-${run.id}`,
      kind: SHELL_ROW,
      at: run.startedAt,
      version: run.version,
      shell: run,
    });
  }
  return insertByTime(rows, extra);
}

/// `rows` with each of `extra` (rows the page adds) before the first chat row that came later.
/// A running turn's status line drawn as its last row (`below`, conversation/turns.ts) stays last.
/// The same array when there are none.
export function insertByTime(rows: AcpmuxRow[], extra: AcpmuxRow[]): AcpmuxRow[] {
  if (extra.length === 0) return rows;
  const added = new Set<string>();
  for (let i = 0; i < extra.length; i += 1) added.add(extra[i]!.id);
  const sorted = extra.length > 1 ? extra.slice().sort((a, b) => a.at - b.at) : extra;
  const out: AcpmuxRow[] = [];
  let r = 0;
  for (let e = 0; e < sorted.length; e += 1) {
    const row = sorted[e]!;
    while (r < rows.length) {
      const item = rows[r]!;
      if (!added.has(item.id) && (item.below === true || item.at > row.at)) break;
      out.push(item);
      r += 1;
    }
    out.push(row);
  }
  while (r < rows.length) out.push(rows[r++]!);
  return out;
}

/// The chip a command leaves in the composer: removable, filled when the prompt goes.
export function shellAttachment(run: ShellRun): ComposerAttachment {
  return {
    id: `shell-${run.id}`,
    kind: "text",
    name: `$ ${run.command}`,
    mimeType: "text/plain",
    size: 0,
    shellRun: run.id,
  };
}

/// `attachments` with each command chip filled from its run: the command, folder, exit status
/// and the end of its output, as the text the agent reads.
export function shellContextAttachments(
  attachments: ComposerAttachment[],
  find: (id: string) => ShellRun | undefined,
): ComposerAttachment[] {
  let out: ComposerAttachment[] | undefined;
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    const run = attachment.shellRun ? find(attachment.shellRun) : undefined;
    if (!attachment.shellRun || !run) {
      if (out !== undefined) out.push(attachment);
      continue;
    }
    const state =
      run.status === "running"
        ? "still running"
        : run.status === "stopped"
          ? "stopped"
          : run.exitCode !== undefined
            ? `exit ${run.exitCode}`
            : "failed";
    const output = run.output.length > MAX_SHELL_CONTEXT ? run.output.slice(-MAX_SHELL_CONTEXT) : run.output;
    const cut = run.truncated || output.length < run.output.length;
    const text = `The user ran this command${run.cwd ? ` in ${run.cwd}` : ""}: ${run.command}\nResult: ${state}${run.error ? ` (${run.error})` : ""}\n${cut ? "Output (its end):" : "Output:"}\n${output.replace(TRAILING_NEWLINE_RE, "")}`;
    if (out === undefined) out = attachments.slice(0, i);
    out.push({ ...attachment, name: `$ ${run.command} (${state})`, text, size: text.length });
  }
  return out ?? attachments;
}

/// Keeps the newest `MAX_SHELL_CHIPS` command chips, other attachments as they are.
export function cappedShellChips(attachments: ComposerAttachment[]): ComposerAttachment[] {
  let count = 0;
  for (let i = 0; i < attachments.length; i += 1) {
    if (attachments[i]!.shellRun) count += 1;
  }
  if (count <= MAX_SHELL_CHIPS) return attachments;
  let toDrop = count - MAX_SHELL_CHIPS;
  const out: ComposerAttachment[] = [];
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    if (attachment.shellRun && toDrop > 0) {
      toDrop -= 1;
      continue;
    }
    out.push(attachment);
  }
  return out;
}
