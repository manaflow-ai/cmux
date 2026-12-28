// Terminals. A terminal lives on the machine (PTY + scrollback) and outlives its viewers. A
// viewer is a stream channel (see bin.ts): DATA frames toward the viewer carry PTY output at
// absolute offsets into the terminal's output, DATA frames toward the machine carry input, and
// the viewer's ACK frames give the offset it has rendered.

import type { TypedFrom } from "../index.ts";

export const TERM_NS = "term";

export type TermInfo = {
  termId: string;
  cols: number;
  rows: number;
  cwd: string;
  cmd: string[];
  createdAt: number;
  /** Total bytes the terminal has written so far. */
  head: number;
  /** Oldest offset still in scrollback. */
  start: number;
  viewers: number;
  exited: boolean;
  code: number | null;
};

/** `open`: create a terminal (or return the one with this id). Over HTTP and the live socket. */
export type TermOpen = { termId?: string; cols?: number; rows?: number; cwd?: string; cmd?: string[]; env?: Record<string, string> };

/**
 * `attach`: start a viewer on `chan`. With `since` (the next offset the viewer expects) the
 * machine resumes exactly there when scrollback still holds it; otherwise it replays the
 * scrollback and sets `reset`. `create` opens the terminal first when it does not exist. With `typed` the offsets of its
 * input count (`TypedFrom`): the machine types each byte once and confirms with an ACK frame how far it has; `typed.at`
 * of the answer is where it is. A machine that does not know this answers without it.
 */
export type TermAttach = { termId: string; chan: number; since?: number; cols?: number; rows?: number; create?: TermOpen | boolean; typed?: TypedFrom };
/** Control adds wakeOnInput when the relay waits for sleeping machines before forwarding keys. */
export type TermAttached = { info: TermInfo; start: number; reset: boolean; typed?: { at: number | null }; wakeOnInput?: true };

/** From a client `wake: false`: a machine asleep is not woken for it, and has it when it links next. */
export type TermResize = { termId: string; cols: number; rows: number; wake?: false };
export type TermKill = { termId: string };
/** `close` from the machine on a viewer channel: the terminal's process exited. */
export type TermClosed = { chan: number; exited?: boolean; code?: number | null; error?: string };
