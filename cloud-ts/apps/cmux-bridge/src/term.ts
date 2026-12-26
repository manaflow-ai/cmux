import type { FromControl, MachineState, TermSeq, ToControl } from "@cloud-ts/protocol";
import { TYPING_NOTES, Typing, stillTyped, type Early } from "../../../packages/client/src/typing.ts";

// A Cloud machine's terminal in this terminal (cli.ts `term`): what it shows before the machine's shell
// answers, what it does with keys typed meanwhile, and how it ends. Apart from cli.ts so a test drives it
// with a socket and a screen of its own.

/** Cursor home, erase the screen, erase the scrollback. */
export const TERM_WIPE = "\x1b[H\x1b[2J\x1b[3J";
/** Back to the line's start and erase it: the status line gives way to the next one, or to the shell. */
const LINE_CLEAR = "\r\x1b[2K";
/**
 * Cursor home and erase the screen, for the shell's first bytes after a status line. The line alone is not enough:
 * a pane that got narrower meanwhile (the tab moved into a split) wrapped the status line onto two rows, and
 * erasing one row left "Connecting to the Cloud ma" above the prompt. Nothing but the status line is on the
 * screen then, and the scrollback is left alone.
 */
const STATUS_WIPE = "\x1b[H\x1b[2J";
/** Ctrl-L: the shell clears the screen and draws its prompt once, at the width it now has. */
const TERM_REDRAW = "\x0c";

/** No word from the machine for this long: the terminal says so and stops waiting. */
export const TERM_GIVE_UP_MS = 240_000;
/** A socket that closed under a running terminal and did not come back for this long: the connection is lost. */
export const TERM_REJOIN_MS = 30_000;
/** A terminal opened again that printed nothing for this long is taken as joined: the keys typed meanwhile go. */
export const TERM_REJOIN_QUIET_MS = 10_000;
/** What the control plane answers when another socket still holds the terminal's id. */
const ID_TAKEN = "terminal id taken";

/** Whether `term` wipes the screen before the machine's first output: asked for, and on a terminal. */
export function termWipes(f: Record<string, string | true>, tty: boolean): boolean {
  return f.clear === true && tty;
}

/**
 * The one line a terminal shows while its machine has not answered: nothing while it only connects (the person,
 * 2026-12-06: "dont need to see connecting to the cloud"; an awake machine answers in a second or two), then
 * that the machine wakes, with the seconds waited. A machine known to sleep says so at once. The list of machines
 * may still call a paused machine ready, so a long wait reads as waking whatever the state said.
 */
/** How long a machine that is not known to sleep or start may take before the terminal says anything. */
export const TERM_QUIET_MS = 4000;

export function termStatus(state: MachineState | undefined, waitedMs: number): string | undefined {
  const asleep = state === "paused" || state === "pausing" || state === "resuming";
  const starting = state === "creating" || state === "booting";
  if (!asleep && !starting && waitedMs < TERM_QUIET_MS) return undefined;
  const words = starting ? "Starting the Cloud machine…" : "Waking the Cloud machine…";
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
  /** The live socket is silent (keys wait here), or it answered after all (they go). Nothing is said on the screen. */
  silent(silent: boolean): void;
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
 * A socket that closes under a running terminal (a control plane restart closes every socket at once) is not
 * the end either: the next socket opens the terminal again under the SAME id, which joins the shell the machine
 * still runs, or starts a new one where it is gone. Nothing says when it is back (the open waits for the machine's
 * link), so each tick changes the size and sets it back: a shell or an editor repaints on that, and its bytes
 * say so. Keys typed meanwhile wait for those bytes, or `TERM_REJOIN_QUIET_MS` under a program that prints nothing.
 * Only a socket that stays away for `TERM_REJOIN_MS` ends the terminal.
 * What is typed is kept until the machine has it (`Typing`), and goes again when a connection died under it. With a
 * machine or a control plane that does not number input, nothing is kept or sent again.
 * `run`: a command typed for the person as the shell's first input, which then stays interactive.
 * `shown`: a status line the caller already drew, so the first bytes erase it too.
 * An error stays on the screen: nothing wipes it, and on a terminal it waits for a key before the program ends.
 */
export function runTerm(o: { io: TermIo; send: (m: ToControl) => void; machineId: string; newTermId: () => string; threadId?: string; state?: MachineState; wipe?: boolean; run?: string; shown?: string }): TermRun {
  const { io, send } = o;
  let termId = o.newTermId();
  let answered = false;
  let failed = false;
  let shown: string | undefined = o.shown;
  let opened = false;
  let state = o.state;
  let dropped = false;
  // A running terminal whose socket closed: `lost` until the next socket, `rejoin` until the terminal is back.
  let lost: number | undefined;
  let rejoin: number | undefined;
  // The socket took keys and answers nothing: what is typed from now on waits, so that a dead one takes no more.
  let silent = false;
  let now = 0;
  // The shell shows nothing but its own prompt: it answered and nobody has typed into it. Never with `run`. Such a
  // shell is asked to redraw (`TERM_REDRAW`) after every change of size, however late: bash redraws a prompt that
  // the new width wraps from the wrong row and leaves the old one above it (seen in a pane 52 wide: the prompt
  // twice), and a tab on its way into a split is resized after it opened, sometimes seconds after.
  let pristine = false;
  // The size the open carried: the shell starts at it, so only another size is sent once it answers.
  let openedAt: { cols: number; rows: number } | undefined;
  const resized = () => {
    const size = io.size();
    send({ op: "term.resize", termId, ...size, wake: false });
    openedAt = size;
    if (pristine && io.tty) own(Buffer.from(TERM_REDRAW));
  };
  // What this program sends by itself: it leaves a paused machine asleep.
  const own = (d: Uint8Array) => send({ op: "term.input", termId, data: Buffer.from(d).toString("base64"), wake: false });
  // The machine numbers input, and says so with its answer to an open (`term.typed`), before the terminal's first bytes.
  let numbered = false;
  let linked = true;
  let asked = false;
  const typing = new Typing({
    // Sent again, it wakes nobody: a person typed it once, and that woke the machine.
    send(d, typed) {
      if (linked) send({ op: "term.input", termId, data: Buffer.from(d).toString("base64"), typed, ...(typed.again ? { wake: false } : {}) });
      return linked;
    },
    reopen: () => open(),
    note: (text) => note(text),
  });
  const note = (text: string) => (io.tty ? io.out(`\r\n\x1b[2m[${text}]\x1b[0m\r\n`) : io.err(`Cloud terminal: ${text}`));
  const keys = (d: Uint8Array, typed?: number) => (numbered ? typing.type(d, typed) : send({ op: "term.input", termId, data: Buffer.from(d).toString("base64") }));
  /** What was typed while there was no terminal to type it into. */
  const typeAhead = () => {
    const waited = ahead.splice(0);
    const typed = stillTyped(waited);
    if (waited.length && !typed.length) note(TYPING_NOTES.late);
    for (const e of typed) keys(e.data, e.typed);
  };
  const joined = () => {
    rejoin = undefined;
    send({ op: "term.resize", termId, ...io.size(), wake: false });
    typeAhead();
  };
  // The chat is named with it: its terminal opens where its agent works on the machine, not at home.
  let asleep = false;
  // How far this screen has the shell's output, for a control plane that says so. Back on a new connection it asks for
  // what came after that, and hears when that was all.
  let has: TermSeq = ["", 0];
  /** What of a piece is new here. Undefined: some before it is gone for good. */
  const fresh = (d: Buffer, seq: TermSeq | undefined): Buffer | undefined => {
    if (!seq) return d;
    const at = seq[0] === has[0] ? has[1] : seq[1];
    if (seq[1] + d.length >= at) has = [seq[0], seq[1] + d.length];
    return seq[1] > at ? undefined : d.subarray(at - seq[1]);
  };
  // One row less, then the real size: the program in front repaints.
  const repaint = () => {
    const { cols, rows } = io.size();
    send({ op: "term.resize", termId, cols, rows: Math.max(1, rows - 1), wake: false });
    send({ op: "term.resize", termId, cols, rows, wake: false });
  };
  const open = () => {
    openedAt = io.size();
    // Back after a lost connection with nothing typed meanwhile: that is nobody asking, and a paused machine sleeps on.
    asleep = rejoin !== undefined && !ahead.length && !typing.unconfirmed;
    asked = true;
    send({ op: "term.open", machineId: o.machineId, termId, ...openedAt, ...(o.threadId ? { threadId: o.threadId } : {}), ...(asleep ? { wake: false } : {}), has, typed: typing.from });
  };
  let wipe = o.wipe === true;
  const ahead: Early[] = [];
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
        const data = Buffer.from(m.data, "base64");
        const rest = fresh(data, m.seq);
        // A hole in the middle would leave half a screen: a clean one, and the program draws itself anew.
        if (!rest) {
          io.out(STATUS_WIPE);
          repaint();
        }
        if (!answered) {
          answered = true;
          if (wipe) io.out(TERM_WIPE);
          else if (shown && io.tty) io.out(STATUS_WIPE);
          shown = undefined;
          // Typed ahead or `run`: the redraw goes first, the line is still empty; from then on the screen is theirs.
          pristine = true;
          wipe = false;
          // The pane was laid out while the machine was asked (a resize then would have been dropped): the size it has
          // now, and the prompt the shell drew at the old one is drawn again. The same size sends nothing.
          const size = io.size();
          if (size.cols !== openedAt?.cols || size.rows !== openedAt?.rows) resized();
          if (o.run || ahead.length) pristine = false;
          typeAhead();
          if (o.run) keys(Buffer.from(`${o.run}\n`));
        } else if (rejoin !== undefined) joined();
        io.out(rest ?? data);
      } else if (m.op === "term.typed" && m.termId === termId) {
        if (!m.repeats) {
          // An older control plane took over (it went back a version): as with one from the start.
          if (numbered) typing.restart();
          numbered = false;
          return;
        }
        numbered = true;
        if (asked && m.w === typing.from.w) {
          asked = false;
          typing.opened(m.at);
        } else typing.typed(m.at, m.w);
      } else if (m.op === "term.exit" && m.termId === termId) io.exit(m.code ?? 0);
      else if (m.op === "error") {
        // The socket that went still holds the id for the control plane: a new id, a new shell.
        if (rejoin !== undefined && m.message === ID_TAKEN) {
          termId = o.newTermId();
          has = ["", 0];
          typing.restart();
          return open();
        }
        run.fail(m.message);
      }
    },
    socket(state) {
      if (failed) return;
      linked = state === "open";
      if (state === "closed") {
        if (answered) {
          lost ??= now;
          rejoin = undefined;
        } else if (opened) dropped = true;
        silent = false;
        return;
      }
      opened = true;
      if (lost !== undefined) {
        lost = undefined;
        rejoin = now;
        return open();
      }
      if (!dropped || answered) return;
      dropped = false;
      termId = o.newTermId();
      has = ["", 0];
      typing.restart();
      open();
    },
    silent(is) {
      silent = is;
      if (!is && answered && lost === undefined && rejoin === undefined) typeAhead();
    },
    input(d) {
      if (failed) return io.exit(1);
      // Numbered input may go into a connection that is dead or only coming back: what the machine does not confirm goes again.
      if (answered && numbered) {
        pristine = false;
        return typing.type(d);
      }
      // Keys typed while the terminal is away wait: the control plane drops input for a terminal it has not opened.
      if (lost !== undefined || rejoin !== undefined) {
        ahead.push({ data: d, typed: Date.now() });
        // Asked for as nobody's until now: it is somebody's, and its machine may have to wake.
        if (rejoin !== undefined && asleep) open();
        return;
      }
      // A silent socket may be a dead one: it gets nothing more until it answers.
      if (silent && answered) return void ahead.push({ data: d, typed: Date.now() });
      if (answered) {
        pristine = false;
        return keys(d);
      }
      if (d.includes(3) || d.includes(4)) {
        if (shown && io.tty) io.out(`${LINE_CLEAR}`);
        send({ op: "term.close", termId });
        return io.exit(130);
      }
      ahead.push({ data: d, typed: Date.now() });
    },
    resize() {
      if (!answered || lost !== undefined) return;
      // A shell nobody typed into is asked for a clean screen with it (`pristine`).
      resized();
    },
    tick(waitedMs) {
      now = waitedMs;
      if (failed) return;
      if (numbered) typing.tick();
      if (lost !== undefined && waitedMs - lost >= TERM_REJOIN_MS) return run.fail("the connection to the Cloud machine was lost");
      // On a silent socket nothing is joined: what waits would go into a dead one.
      if (rejoin !== undefined && !silent) {
        // A repaint also says that the terminal is back. Where the control plane says so itself, nothing is drawn twice.
        if (waitedMs - rejoin >= TERM_REJOIN_QUIET_MS) joined();
        else if (waitedMs > rejoin && !has[0]) repaint();
      }
      if (answered) return;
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
