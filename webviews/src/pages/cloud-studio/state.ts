// What the Mac sends this page (StudioChatReact.swift `reactSnapshot`) and the ops it takes.
export type StudioRow = {
  seq: number;
  /** Unix ms; 0 from a helper that sends no time. */
  at: number;
  kind: string;
  turn: string;
  id: string;
  label: string;
  text: string;
  choices: string[];
};

export type StudioAgent = { id: string; name: string };
export type StudioLink = "starting" | "offline" | "online" | "signin" | "unpaired" | "missing" | "recovery";

export type StudioState = {
  session: string;
  workspace: string;
  agent: string;
  agents: StudioAgent[];
  model: string;
  effort: string;
  mode: string;
  /** Empty for an agent whose levels or permissions Cloud does not set. */
  efforts: string[];
  modes: string[];
  draft: string;
  /** Moves only when the Mac, not this page, changed the draft (a refused send gives its text back). */
  draftEpoch: number;
  /** The log's rows past `after`; 0 when `rows` is the whole log (state `mergeState`). */
  after: number;
  rows: StudioRow[];
  more: boolean;
  /** A message on its way: drawn until the log holds the row with its id. */
  pending?: { id: string; text: string };
  /** The first message went: the agent is fixed. */
  sent: boolean;
  busy: boolean;
  stopping: boolean;
  link: StudioLink;
  notice: string;
  retryable: boolean;
  question?: StudioRow;
};

export const EMPTY: StudioState = {
  session: "",
  workspace: "",
  agent: "codex",
  agents: [],
  model: "",
  effort: "",
  mode: "",
  efforts: [],
  modes: [],
  draft: "",
  draftEpoch: 0,
  after: 0,
  rows: [],
  more: false,
  sent: false,
  busy: false,
  stopping: false,
  link: "starting",
  notice: "",
  retryable: false,
};

/** The next state over what the page holds: a publish carries only the rows the page lacks. */
export function mergeState(held: StudioState, next: StudioState): StudioState {
  if (!next.after) return next;
  return {
    ...next,
    after: 0,
    rows: [...held.rows.filter((row) => row.seq <= next.after), ...next.rows],
  };
}

/** The rows drawn: the log, and the message on its way until the log has its own row. */
export function shownRows(state: Pick<StudioState, "rows" | "pending">): StudioRow[] {
  const { pending, rows } = state;
  if (!pending || rows.some((row) => row.kind === "user" && row.id === pending.id)) return rows;
  const seq = (rows.at(-1)?.seq ?? 0) + 1;
  return [
    ...rows,
    {
      seq,
      at: rows.at(-1)?.at ?? 0,
      kind: "user",
      turn: pending.id,
      id: pending.id,
      label: "",
      text: pending.text,
      choices: [],
    },
  ];
}

export const OP = "cmux.cloudStudio.";
