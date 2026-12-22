// The rows the app's Metal transcript draws, as this page draws them (DEBUG and bench builds): the
// words are already localized and shortened, folds are already applied, and the order is the
// transcript's. The app keeps the same ordered list, so an op is a place in it. Its Swift reader is
// CmuxNextAgentPane `MetalTranscript/AgentPaneMetalPageRow.swift`.

/** The page's one call of the native host for these rows (`postNative`). */
export const METAL_ROWS_OP = "pane.metalRows";

/** Words around a time that ticks: the app counts it from `base` (epoch ms, this Mac's clock). */
export type MetalClock = {
  before: string;
  after: string;
  base: number;
  /** Not drawn before it counts this many ms (a quick call shows no time). */
  from?: number;
};

export type MetalButton = { id: string; label: string; icon?: string; primary?: true; disabled?: true };

/**
 * - `prompt`: the person's bubble; `date` is the timestamp line over it.
 * - `text`: Markdown (a reply).
 * - `line`: one quiet line (a call, a group, a run, a thought); opened, `text` is under it, or its
 *   shell card when it has a `cmd`.
 * - `diff`: one file's change under an opened line; `text` is its patch.
 * - `head`: a turn's "Worked for" or ticking "Working for" line.
 * - `live`: the running turn's status line.
 * - `edit`: an edited-files card; `text` is its files' patch.
 * - `error`: a failed turn's card; `text` is its raw error.
 * - `received`: another agent's message line; `body` is its opened words.
 * - `footer`: a turn's buttons.
 * - `note`: any other row's words.
 * - `end`: the room under the last row.
 */
export type MetalRowKind =
  "prompt" | "text" | "line" | "diff" | "head" | "live" | "edit" | "error" | "received" | "body" | "footer" | "note" | "end";

export type MetalRow = {
  /** Stable while the row is: the transcript row's id, or the call, group or run key of a line in it. */
  id: string;
  /** Grows each time the row is sent again. */
  v: number;
  k: MetalRowKind;
  text?: string;
  label?: string;
  icon?: string;
  state?: "running" | "failed";
  /** After the label in the failure red: "Failed", "(2 failed)". */
  word?: string;
  /** Lines added and removed: ["+12", "-3"]. */
  counts?: string[];
  clock?: MetalClock;
  /** The action that opens or closes it; none draws no chevron. */
  toggle?: string;
  open?: true;
  cmd?: string;
  /** A picture the call returned, as a data URL: a chip at the line's end, whole once open. */
  image?: string;
  buttons?: MetalButton[];
  date?: string;
  /** What the row stands under, for its room: a footer or a card. */
  under?: MetalRowKind;
  /** A `head` with no reply under it, or a footer that shows at rest. */
  alone?: true;
  shown?: true;
  tone?: number;
  at?: number;
};

export type MetalOp =
  | { op: "splice"; at: number; remove: number; rows: MetalRow[] }
  /** Row `at`, which must be `id`, had `add` put on the end of its `text`. */
  | { op: "text"; at: number; id: string; add: string };

export type MetalBatch = {
  /** The chat. */
  s: string;
  /** The list: a new number starts an empty one. */
  g: number;
  /** This batch's place in it, from 0. */
  n: number;
  /** More of this change follows: the app applies it whole, with the last part. */
  part?: true;
  /** Rows in the list once applied. */
  count: number;
  ops: MetalOp[];
};

export type MetalReply = { resync?: boolean };
