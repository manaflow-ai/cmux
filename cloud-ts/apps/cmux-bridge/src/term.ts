import type { FromControl, MachineState, ToControl } from "@cloud-ts/protocol";

// A Cloud machine's terminal in this terminal (cli.ts `term`): what it shows before the machine's shell
// answers, what it does with keys typed meanwhile, and how it ends. Apart from cli.ts so a test drives it
// with a socket and a screen of its own.

/** Cursor home, erase the screen, erase the scrollback. */
export const TERM_WIPE = "\x1b[H\x1b[2J\x1b[3J";
/** Back to the line's start and erase it: the status line gives way to the next one, or to the shell. */
const LINE_CLEAR = "\r\x1b[2K";

/** No word from the machine for this long: the terminal says so and stops waiting. */
export const TERM_GIVE_UP_MS = 240_000;

/** Whether `term` wipes the screen before the machine's first output: asked for, and on a terminal. */
export function termWipes(f: Record<string, string | true>, tty: boolean): boolean {
  return f.clear === true && tty;
}

/**
 * The one line a terminal shows while its machine has not answered: nothing for the first moment (an awake
 * machine answers within it), then that it connects, then that the machine wakes, with the seconds waited.
 * A machine known to sleep says so at once. The list of machines may still call a paused machine ready, so
 * a long wait reads as waking whatever the state said.
 */
export function termStatus(state: MachineState | undefined, waitedMs: number): string | undefined {
  const asleep = state === "paused" || state === "pausing" || state === "resuming";
  const starting = state === "creating" || state === "booting";
  if (!asleep && !starting && waitedMs < 1500) return undefined;
  const words = starting ? "Starting the Cloud machine…" : asleep || waitedMs >= 8000 ? "Waking the Cloud machine…" : "Connecting to the Cloud machine…";
  return waitedMs >= 5000 ? `${words} ${Math.floor(waitedMs / 1000)} s` : words;
}

export type TermIo = {
  /** The screen is a terminal: status lines redraw in place, and an error waits for a key. */
  tty: boolean;
  out(data: string | Uint8Array): void;
  err(line: string): void;
  size(): { cols: number; rows: number };
  exit(code: number): void;
};

export type TermRun = {
  /** A message of the live socket. */
  message(m: FromControl): void;
  /** The live socket opened or closed. */
  socket(state: "open" | "closed"): void;
  /** Keys from this terminal. */
  input(d: Uint8Array): void;
  /** This terminal changed size. */
  resize(): void;
  /** Time passed: `waitedMs` since the start. Redraws the status line; gives up after `TERM_GIVE_UP_MS`. */
  tick(waitedMs: number): void;
  /** The machine's state, learned after the open went out: only the status line's wording follows it. */
  machine(state: MachineState | undefined): void;
  /** Ends with `message` on the screen. On a terminal it stays until a key, so a tab that closes with its program still shows it. */
  fail(message: string): void;
};

/**
 * Opens terminal `termId` on `machineId` over `send` and runs it on `io`.
 *
 * Before the machine's first bytes the screen is never blank for long: `termStatus` names what it waits for.
 * Keys typed meanwhile are kept and go to the shell when it answers (the control plane drops input for a
 * terminal it has not opened yet); Ctrl-C and Ctrl-D give the wait up. The size goes again with the first
 * bytes: a resize sent while the open still waited for the machine was dropped too, which left the
 * machine's terminal at the size this one had when it started (text wrapped a column early or late).
 * A socket that closes while the machine still wakes opens the terminal again on the next one, under a new id
 * (the first open may still land for the socket that is gone); the reconnect alone would wait for ever.
 * An error stays on the screen: nothing wipes it, and on a terminal it waits for a key before the program ends.
 */
export function runTerm(o: { io: TermIo; send: (m: ToControl) => void; machineId: string; newTermId: () => string; threadId?: string; state?: MachineState; wipe?: boolean }): TermRun {
  const { io, send } = o;
  let termId = o.newTermId();
  let answered = false;
  let failed = false;
  let shown: string | undefined;
  let opened = false;
  let state = o.state;
  let dropped = false;
  // The chat is named with it: its terminal opens where its agent works on the machine, not at home.
  const open = () => send({ op: "term.open", machineId: o.machineId, termId, ...io.size(), ...(o.threadId ? { threadId: o.threadId } : {}) });
  let wipe = o.wipe === true;
  const ahead: Uint8Array[] = [];
  const status = (line: string | undefined) => {
    if (!line || line === shown) return;
    // On a terminal the line redraws in place; piped, each new wording is one line on stderr (never the seconds).
    if (io.tty) io.out(`${LINE_CLEAR}\x1b[2m${line}\x1b[0m`);
    else if (shown?.replace(/ \d+ s$/, "") !== line.replace(/ \d+ s$/, "")) io.err(line);
    shown = line;
  };
  const run: TermRun = {
    message(m) {
      if (failed) return;
      if (m.op === "term.data" && m.termId === termId) {
        if (!answered) {
          answered = true;
          if (wipe) io.out(TERM_WIPE);
          else if (shown && io.tty) io.out(LINE_CLEAR);
          wipe = false;
          send({ op: "term.resize", termId, ...io.size() });
          for (const d of ahead.splice(0)) send({ op: "term.input", termId, data: Buffer.from(d).toString("base64") });
        }
        io.out(Buffer.from(m.data, "base64"));
      } else if (m.op === "term.exit" && m.termId === termId) io.exit(m.code ?? 0);
      else if (m.op === "error") run.fail(m.message);
    },
    socket(state) {
      // A socket that closed took its terminal with it (the control plane ends a terminal with its socket).
      if (state === "closed") {
        if (answered) run.fail("the connection to the Cloud machine was lost");
        else if (opened) dropped = true;
        return;
      }
      opened = true;
      if (!dropped || answered || failed) return;
      dropped = false;
      termId = o.newTermId();
      open();
    },
    input(d) {
      if (failed) return io.exit(1);
      if (answered) return send({ op: "term.input", termId, data: Buffer.from(d).toString("base64") });
      if (d.includes(3) || d.includes(4)) {
        if (shown && io.tty) io.out(`${LINE_CLEAR}`);
        send({ op: "term.close", termId });
        return io.exit(130);
      }
      ahead.push(d);
    },
    resize() {
      if (answered) send({ op: "term.resize", termId, ...io.size() });
    },
    tick(waitedMs) {
      if (answered || failed) return;
      if (waitedMs >= TERM_GIVE_UP_MS) return run.fail("the Cloud machine did not answer");
      status(termStatus(state, waitedMs));
    },
    machine(known) {
      state = known ?? state;
    },
    fail(message) {
      if (failed) return;
      failed = true;
      if (!io.tty) {
        io.err(`Cloud terminal: ${message}`);
        return io.exit(1);
      }
      io.out(`${shown ? LINE_CLEAR : "\r\n"}Cloud terminal: ${message}\r\n\x1b[2mPress any key to close.\x1b[0m`);
    },
  };
  open();
  run.tick(0);
  return run;
}
