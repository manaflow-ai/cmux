// The rows the app's Metal transcript draws, as this page draws them (DEBUG and bench builds): the
// words are already localized and shortened, folds are already applied, and the order is the
// transcript's. The app keeps the same ordered list, so an op is a place in it. Its Swift reader is
// CmuxNextAgentPane `MetalTranscript/AgentPaneMetalPageRow.swift`.

import type { HoverFact } from "../chips/FactsHoverCard";
import type { MetalBand, MetalBlock, MetalPicture } from "./md/schema";

/** The page's one call of the native host for these rows (`postNative`): a `batch` of them, or one of what the page tells the
 * app besides: `jump`, `gaveUp` (`MetalReply`), or `copied: {id, action, word}`, once the clipboard took what that press
 * copies, for the button to say `word` a moment. */
export const METAL_ROWS_OP = "pane.metalRows";

/** Words around a time that ticks: the app counts it from `base` (epoch ms, this Mac's clock). */
export type MetalClock = {
  before: string;
  after: string;
  base: number;
  /** Not drawn before it counts this many ms (a quick call shows no time). */
  from?: number;
};

/** "3 new messages", and "New" for a place too narrow for that. */
export type MetalNews = { label: string; word: string };

export type MetalButton = {
  id: string;
  label: string;
  icon?: string;
  primary?: true;
  disabled?: true;
  /** The words of its tooltip where they are not its `label`: of a `disabled` one why it cannot be pressed. */
  tip?: string;
  /** What only a screen reader says of it, after its `label`. */
  help?: string;
  /** It is set now: a bookmark, a pin, the message being read aloud. */
  on?: true;
  /** It opens a menu: its press says where the app has it. */
  menu?: true;
};

/**
 * - `prompt`: the person's bubble; `date` is the timestamp line over it, `over` what it sent, between them. No `text` and no
 *   `md`: there is no bubble. With `fold`, one taller than 20 lines shows them,
 *   the last one fading out, until it is open (`toggle`).
 * - `text`: Markdown (a reply). Its `md` is what is drawn; `text` is its source, for an app that asks no `md`.
 * - `line`: one quiet line (a call, a group, a run, a thought); opened, `text` is under it, or its
 *   shell card when it has a `cmd`; a call with arguments opens to `field` and `result` rows.
 * - `diff`: one file's change under an opened line; `text` is its patch, each edit from its `diff --git` line.
 * - `field`: one argument of an opened call, by its name; the first has the card's heading, and the rest are in its card
 *   (`joins`, `more`). `result`: what came back, in a card of its own under them; no `text` when nothing did.
 * - `found`: what a read or a file search found, under its opened line: its `md` is one `peek`, or a `hits` for each file under
 *   the counts (`label`). With `fold`, only its first `rows` are shown, a file's name and each line it matched being one;
 *   whether it is open is the app's to keep, as it is its card's on the page.
 * - `head`: a turn's "Worked for" or ticking "Working for" line.
 * - `live`: the running turn's status line.
 * - `edit`: an edited-files card; open, each of its files is a `diff` row under it (`joins`).
 * - `error`: a failed turn's card; `text` is its raw error.
 * - `received`: another agent's message line; `body` is its opened words, Markdown as a `text`'s are.
 * - `footer`: a turn's buttons. `quiet`: it has no line, and they come over the gap under the row above it.
 * - `note`: any other row's words.
 * - `face`: a part of a row that none of these is: it is all its `face`.
 * - `end`: the room under the last row.
 */
export type MetalRowKind =
  | "prompt"
  | "text"
  | "line"
  | "diff"
  | "field"
  | "result"
  | "found"
  | "head"
  | "live"
  | "edit"
  | "error"
  | "received"
  | "body"
  | "footer"
  | "note"
  | "face"
  | "end";

export type MetalRow = {
  /** Stable while the row is: the transcript row's id, or the call, group or run key of a line in it. */
  id: string;
  /** Grows each time the row is sent again. */
  v: number;
  k: MetalRowKind;
  /** The transcript row it is a line of, when that is not its `id`: what the reader's place is kept by. */
  row?: string;
  /** The gap over the first row a transcript row makes, in px at Interface Size 1, not its own height or padding; the chat's
   * first has none, nor one that stands in the gap of the row under it. Of the `end`: the room it is. Of what stands under a
   * prompt's bubble: from the bottom of the one over it to its own 16 px line, or to the `error`'s card. */
  above?: number;
  /** The record that row was made by, for the page of history a reopened chat reads first. */
  seq?: number;
  /**
   * The scroll boxes it is in, outermost first: of opened runs and groups (RunScroll.tsx), by their lines' ids, and of an
   * opened card of edited files (EditedFilesCard.tsx), by its `edit` row's. Rows of one box follow each other.
   */
  run?: string[];
  /** The line of a run or group with a call still running: its box stays at its end as lines arrive. */
  follows?: true;
  /** In an opened edits group: 16 px in, a hairline at its left (conversation.css `.cv-tool-group`). */
  inset?: true;
  /** How far in from the column's left it stands, with all it draws; its right edge stays. */
  indent?: number;
  text?: string;
  /** What it draws, in place of `text`: the Markdown of a `text` or a `body`, a `prompt` with more than plain words, a `found`.
   * Beside its `text`: of an output with a `raw`. */
  md?: MetalBlock[];
  /** Over a `prompt`'s bubble, at its right edge, top to bottom. */
  over?: MetalBand[];
  /** Over the bubble of a prompt the Chief sent for the person: who sent it, after its picture (`pic`, asked for as the others are) or
   * its letters. */
  from?: { label: string; pic?: string; text?: string };
  /** Something in `md` is drawn without an answer the page has not asked for: `near` (press.ts) asks. */
  asks?: true;
  label?: string;
  icon?: string;
  state?: "running" | "failed";
  /** After the label in the failure red: "Failed", "(2 failed)". */
  word?: string;
  /** Its tooltip: of an `edit` of one file the file's whole path, of a `live` line that tries again what failed, of a `received`
   * who wrote it. */
  tip?: string;
  /** Lines added and removed: ["+12", "-3"]. */
  counts?: string[];
  /** Of a closed `edit`: the words that stand in the place of its counts under the pointer. */
  view?: string;
  clock?: MetalClock;
  /** The action that opens or closes it; none draws no chevron. */
  toggle?: string;
  open?: true;
  /**
   * Of a prompt that may be taller than 20 lines, which the app measures: the words of the line under it, closed and open.
   * `head`: it is folded whatever it measures, and its `text` may be only the start of its words until it is open. `rows`: the
   * lines it shows while folded, in place of 20. Of a `found`: `rows`.
   *
   * Of a call's output, with `tail`: past that many lines or characters only its end is drawn, under a "…", until it is open
   * (conversation/toolOutputModel.ts `outputTail`). `text` is always all of it. The app cuts it and keeps whether it is open;
   * but one with a `press` is Markdown that is cut now: the press opens or closes it, and its `md` is what it draws then.
   */
  fold?: {
    more: string;
    less: string;
    head?: true;
    rows?: number;
    tail?: readonly [lines: number, chars: number];
    press?: string;
    open?: true;
  };
  /** Of a thought's line: it is a title, and a blank line parts it from its `text`. Its time is `took`, at the line's right
   * end, open or closed. */
  heading?: true;
  gap?: true;
  cmd?: string;
  /** The colours of `cmd`: stretches of it from its start, line ends counted, each one's length in UTF-16 units and its style as
   * in `MetalInk`; past them it is plain. */
  cmdInk?: number[];
  /** Around `cmd` in its shell card: the folder it ran in, how long it took, and a failed one's "Exit code 1". */
  folder?: string;
  took?: string;
  exit?: string;
  /** Over a `field` or a `result`: the heading of its card, "Input" or "Output". */
  head?: string;
  /**
   * How a `field`'s value is drawn: `prose` wraps, `value` is one word or number, `tree` is indented JSON, `markdown` is
   * Markdown, its `md` with it. A `result` with `markdown` is Markdown's source; without it, it is an output's text.
   * Of a `result` of an opened server call that is no output card: `json` is what was asked as it came, in the quiet ink, and
   * `code` a script or its value in the text's, each in a box of its own that wraps; `lines` the calls a script made, with none.
   * Of a `note` at an opened server call's cards: `name` is the call's own over them, `raw` the line under them that opens
   * the call as it came, a `result` for each of its parts. Of one under a prompt: `send` is its Send now, whatever it says, at the bubble's edge.
   * `new` is the line over what came since the reader looked, a rule in the accent with `label` at its end, or `word` where that
   * has no room. Under an opened message's `body`: `details` is the link to how a received one came, its `text` once it is open,
   * or to the call that sent one, whose rows follow with an `indent`; `aside` says where it was sent from, or what came of an
   * answer, in quiet words. `context` is the line over a prompt the Chief sent, what it showed its agent with it: open, its `text`
   * is a box that scrolls in itself; the prompt's `above` is from there, and its `date` is over this line.
   */
  look?:
    | "prose"
    | "value"
    | "tree"
    | "markdown"
    | "json"
    | "code"
    | "lines"
    | "name"
    | "raw"
    | "send"
    | "new"
    | "details"
    | "aside"
    | "context";
  /**
   * Of a `result`: it is a part of an opened server call as it came, or of a script, whose heading is small and close over it.
   * `raw`: of the call that Raw opened, which Find leaves out.
   */
  part?: "call" | "raw";
  /** The colours of a `result` that is `code` or `lines`, as a `MetalInk`'s `runs`, with 16 for the ink of what failed; none: it is plain. */
  textInk?: number[];
  /** Of an output with `markdown`: the words of the line under its card that shows its `text` in place of its `md`, `wrap` then
   * being its Wrap lines. Which of the two shows is the app's to keep. */
  raw?: string;
  /**
   * Whether an opened card (a `diff`, a shell card, a call's output) wraps its long lines now. With it the card has
   * a Wrap lines button, action `wrap`, which flips every card of its kind; without, none, and its lines wrap.
   */
  wrap?: boolean;
  /** Of a call's `line`: the pictures it returned or wrote. Open, all of them, in a row under it that wraps; else one, small at its
   * end, its words the line's. */
  pictures?: MetalPicture[];
  /** Of a `prompt`, the row under its bubble, which shows under the pointer. */
  buttons?: MetalButton[];
  /** A `footer` or a `note` that takes no room: it is in the gap under the row over it. */
  quiet?: true;
  date?: string;
  /** Of a `head`: what came since the reader looked begins with it. Its rule is in the accent, and this is at its end. */
  news?: MetalNews;
  /** An empty box `h` tall, which the page lays something of its own over: of a `prompt`, in its bubble's place, the editor of its
   * words; of a `note` under a footer, the turn's Timeline, and under an opened message, the editor of an answer. There is one at
   * a time. */
  editing?: { h: number };
  /** A `note` or an `error` under a prompt's bubble, at its right edge: how it was sent, its Send now, or why it was not. */
  trailing?: true;
  /** A `diff` or a `field` in the card of the row above it, and one that another follows in the same card. */
  joins?: true;
  more?: true;
  /** A `diff`'s edits with no line numbers, by their order in `text`: fragments with no known place in the file. */
  bare?: number[];
  /** A `diff`'s words for an edit that changed no line, when one of them has none. */
  none?: string;
  /** A `head` with no reply under it, or a footer that shows at rest. */
  alone?: true;
  shown?: true;
  tone?: number;
  /** Of a `received` whose name opens its chat (action `sender`): what is read out for the name. */
  sender?: string;
  /** That chat, once the page knows which it is: what a right-click or a hover card on the name is of. */
  session?: string;
  /** When a `received` came, a `prompt` was sent or a turn ended, in epoch ms: its age is said by its buttons. */
  at?: number;
  /** Of a `line` or a `note`: the part of its `label` that Find reads, from and to. The rest, and any other line, says what is
   * under it in short, which Find leaves out (`data-find-skip`). */
  find?: readonly [from: number, to: number];
  /** Of a call's `line`: what stands at its end, before its time. */
  marks?: MetalMarks;
  /** Of a `line`: the parts of its `label` that a hover card says more of (chips/FactsHoverCard.tsx), a file's name its whole path. */
  facts?: MetalFact[];
  /** What the row draws, as the page laid it out: the app draws this in place of a `line`'s, a `received`'s or a `note`'s own
   * drawing. Its words are the row's `label` and `word` for a screen reader. */
  face?: MetalFace;
};

/** The page a call that still runs serves, by its address `words`: a press on it is the action `page`, `label` what is read out
 * for it. Then what a dot means that says its result has not been seen, and the words for a call the reader approved. */
export type MetalMarks = { page?: { label: string; words: string }; fresh?: string; approved?: string };

export type MetalFact = HoverFact & { at: readonly [from: number, to: number] };

/** px from the column's left and from the face's top. */
export type MetalRect = readonly [x: number, y: number, w: number, h: number];

/**
 * A row, or a part of one, as the page laid it out in a column `w` wide, `h` tall (face.ts): what it draws, back to front. In
 * another width it stands as it is, its `cut` words up to the column's end, until the page has laid it out again.
 */
export type MetalFace = {
  w: number;
  h: number;
  at: MetalPiece[];
  /** What the pointer can be on, the last over those before it. */
  spots?: MetalSpot[];
  /** A selection takes its words: a press on them outside its spots selects. */
  select?: true;
};

/**
 * One thing it draws, in `r`, the colour of slot `c` of the page's paints (`MetalPaints`). With the pointer on a spot, the slot
 * `on` has for it, if any. By what it has: words `t`, an `icon`, an outline `d`, a picture `img`, or none of these: a box.
 */
export type MetalPiece = {
  r: MetalRect;
  c: number;
  on?: (readonly [spot: number, slot: number])[];
  /** One line of words, in the box of its line of text, at size `px` and weight `wt` (400), in the code face with `mono`; `ls`
   * more between two letters, digits of one width with `tab`. `cut`: they go on, and end with this at the box's right edge.
   * `gap`: what is between them and the words before them in a copy. `skip`: Find leaves them out (`data-find-skip`). `still`: a
   * selection does, in a face it takes others of (`user-select: none`). */
  t?: string;
  px?: number;
  wt?: number;
  it?: true;
  mono?: true;
  tab?: true;
  ls?: number;
  cut?: "…" | "";
  gap?: " " | "\n";
  skip?: true;
  still?: true;
  /** One of the app's icons, by its name: a tool row's cut of it with `row`, a quarter turned to the right with `turned`. */
  icon?: string;
  row?: true;
  turned?: true;
  /** An svg path, scaled by `sx` and `sy` with its origin at `x`, `y` in `r`: filled, by the even-odd rule with `even`, or
   * drawn along with `line`, in the path's own units, its ends and corners round with `round`; not in the circle `hole`, whose
   * middle is in `r` too. */
  d?: string;
  o?: readonly [sx: number, sy: number, x: number, y: number];
  even?: true;
  hole?: readonly [x: number, y: number, radius: number];
  /** A picture the app asks for by this, as for a prompt's, over the pieces before it: it fills `r`, by its middle with `fill`. */
  img?: string;
  fill?: true;
  /** Of a box: drawn along inside its edges, that wide; its corners' radius, or a picture's. */
  line?: number;
  round?: number;
};

/** A part of a face under the pointer. `press`: a click on it, as a button's. `card`: a hover card says more of it. */
export type MetalSpot = {
  /** One for each line it is on. */
  r: MetalRect[];
  press?: string;
  label?: string;
  tip?: string;
  card?: true;
  menu?: true;
  off?: true;
};

/** Colours of what faces draw, by their slots: red, green and blue to 255, alpha to 1. They stand from slot `from` on, and with 0
 * nothing else does any more. Slot 0 is clear. */
export type MetalPaints = {
  from: number;
  list: readonly (readonly [r: number, g: number, b: number, a: number])[];
};

export type MetalOp =
  | { op: "splice"; at: number; remove: number; rows: MetalRow[] }
  /** Row `at`, which must be `id`, had `add` put on the end of its `text`. */
  | { op: "text"; at: number; id: string; add: string }
  /** The blocks of row `at`, which must be `id`, from `from` to `to` (to the end without it) are `md` now. */
  | { op: "md"; at: number; id: string; from: number; to?: number; md: MetalBlock[] }
  /** The last block of that row, a fence still open, had `add` put on the end of its `code`. */
  | { op: "code"; at: number; id: string; add: string };

/**
 * The colours of a block of code, for an ask (`{ink: [{id, at}]}`): of row `id`, the block at place `at` of its `md`, or its
 * `text` when it is a `diff` (`at` ""). It changes no row.
 */
export type MetalInk = {
  id: string;
  at: string;
  /** The length of the text it is of: the app has another there when it changed since. */
  n: number;
  /**
   * Empty: the block is drawn in one colour. Else for each line how many stretches it has, then each one's length and
   * style; past them the line is plain. A `diff`'s lines are its removed, added and unchanged ones as `text` has them,
   * without their marks. A style is 0 for plain, or 1 + the slot of the terminal's palette.
   */
  runs: number[];
};

/** A picture's bytes, for an ask (`{pics: [ID]}`) or once the reader tried again. It changes no row. */
export type MetalPic = {
  id: string;
  /** Its natural size in pixels, 0 when it is not known. */
  w: number;
  h: number;
  /** A data URL of it, at most twice the size a prompt's is drawn at; without it, it cannot be read. */
  data?: string;
};

/**
 * What the page brings into view, once the rows of its batch are in the list: a row of the list, or every one of the transcript
 * row `row`. In view whole it stays where it is, else it goes a third of the way down and the view leaves the chat's end.
 * `land`: the chat was opened with news, for a reader who is at its end only. `under`: its top goes that many px below the
 * view's wherever it was, over a glide with a `ride` when it is near, and with `flash` its bubble, the list's row by that very
 * name, lights up for a moment (a jump of the prompt rail or of its keys). `by`: nothing is brought into view, the reader
 * scrolls so far, eased with `glide`. `from`, `to`: words of `row`, by their places in its Markdown (md/offsets.ts), go to the
 * middle of the view, marked for a moment with `flash`.
 */
export type MetalGo =
  | { row: string; land?: true }
  | { row: string; under: number; ride?: "step" | "jump"; flash?: true }
  | { by: number; glide?: true }
  | { row: string; from: number; to: number; flash?: true };

/**
 * The comments on the replies' words, and what the bar over selected words says (`add`); "": the words take none. The whole
 * list each time, in the draft's order, without those whose words the app has not.
 */
export type MetalNotes = { add: string; list: MetalNote[] };
export type MetalNote = {
  id: string;
  /** What its mark says, and what is read out for it. */
  n: string;
  label: string;
  /** Its reply, and its words by their places in the row's Markdown (md/offsets.ts). */
  row: string;
  from: number;
  to: number;
  /** What was written, for the pointer over the mark. */
  text?: string;
  /** Its editor is open. */
  open?: true;
};

/** What Find in Chat looks for. The app marks it in every row it draws, and goes to the current match at each new `step`. */
export type MetalFind = {
  /** "": Find is closed. */
  q: string;
  /** Names the step the reader took to the current match. */
  step?: string;
  /** The first and the last row of the list that the match's transcript row is drawn as, once it is. */
  rows?: readonly [first: string, last: string];
  /** Which of the matches drawn in them it is, from 0. */
  nth?: number;
  /** The theme's colours of a match, of the current match and of its letters: red, green and blue to 255, alpha to 1. The app
   * fits them to what each match stands on, as the page does (ui/highlightContrast.ts). */
  colors?: number[][];
};

/**
 * An equation as KaTeX lays it out, for an ask (`{math: [{tex, block?}]}`) or with the rows it came in; it changes no row, and
 * holds for as long as the page. With no layout it cannot be typeset: its source is what is drawn.
 */
export type MetalMath = {
  /** As the row has it: `block` of a `m` or of a span on a line of its own. */
  tex: string;
  block?: true;
} & Partial<MetalMathLayout>;

/** Every length is in thousandths of the size of the text the equation stands in: x from its left, y down from the baseline. */
export type MetalMathLayout = {
  w: number;
  /** The line it stands in reaches this far over and under the baseline at least. */
  up: number;
  down: number;
  /** The names of the fonts its glyphs are in, for their places in `g`. */
  fonts: string[];
  /** Drawn in its order. */
  ink: MetalMathInk[];
  /** The numbers of an equation on a line of its own, at the right edge of the column: x is from their own left. */
  tag?: { w: number; ink: MetalMathInk[] };
};

/** In one colour: `#rrggbb` or `#rrggbbaa`, or the text's own. */
export type MetalMathInk = {
  c?: string;
  /**
   * Rules and fills, drawn as whole device pixels: the two ends of the longer side each rounded, the shorter side rounded
   * down, one at least, from its rounded top or left. `1`: dashed along its longer side. `2`: a box's lower or right border,
   * whose shorter side is from its rounded bottom or right.
   */
  r?: (readonly [x: number, y: number, w: number, h: number, how?: 1 | 2])[];
  /** Outlines to fill: only what is in the box is seen of the svg path `d`, scaled by `sx` and `sy`, then moved by `dx`, `dy`. */
  p?: [x: number, y: number, w: number, h: number, sx: number, sy: number, dx: number, dy: number, d: string][];
  /** Text in font `font` at `size`: its baseline, and the left of each of its characters (code points). */
  g?: [font: number, size: number, y: number, text: string, ...x: number[]][];
};

/** A font of the page's, WOFF2 in base64, before or with the first equation of a list that draws with it. Its name is its
 * family, then `bold`, `italic` or both. */
export type MetalFont = { name: string; data: string };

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
  /** The reader sent a prompt since the last batch: the app goes to the chat's end, even from far up. */
  sent?: true;
  /** Whether the chat goes on after the list's last row (a page far up holds only the turns around its reader), when that
      changed; a new list starts with false. The end of such a list is not the chat's: a reader who gets there stays there. */
  goesOn?: boolean;
  /** Colours, pictures and equations the app asked for, or equations that are in `ops`; a batch may have nothing else. */
  ink?: MetalInk[];
  pics?: MetalPic[];
  /** Find in Chat from this batch on, when it changed; a new list starts with it closed. */
  find?: MetalFind;
  /** Said once; a batch may have nothing else. */
  go?: MetalGo;
  /** The comments, in Metal only (AppNotes.tsx): once a list has them, and again whenever they changed. */
  notes?: MetalNotes;
  math?: MetalMath[];
  fonts?: MetalFont[];
  /** The theme's colours (colors.ts): with a list's first batch, and again only once they changed. */
  colors?: MetalColors;
  /** The chat's look (look.ts): with a list's first batch once the page knows it, and again only once it changed. */
  look?: MetalLook;
  /** The colours of the faces in it and before it (paints.ts): new ones, or all of them once the theme changed. */
  paints?: MetalPaints;
};

/**
 * `resync`: the app has not the list this batch is a change of, or cannot read it, and wants the whole of it. Once it says so
 * of two lists in a row before it took a change of either, the page says `{gaveUp: true}` in place of a batch and sends no
 * more of the chat until it is asked anew: its own transcript is the one to show.
 */
/**
 * The colours the page's theme resolved to, by what each is for: a name of the app's `MacColor`, `page` (under the
 * transcript) and `selection` (the theme's own, before the app fits it). Red, green and blue to 255, alpha to 1. A colour
 * the app draws as opaque is the page's composited over what it is drawn on; a translucent one is as the page has it.
 */
export type MetalColors = {
  dark: boolean;
  roles: Record<string, readonly [r: number, g: number, b: number, a: number]>;
};

/**
 * What the person's chat display asks of the rows. `plain`: the chat draws as the app's own rows do (any other font, size,
 * look or high contrast is the page's). `column`: the transcript's cap in px at a ui scale of 1, 0 to fill the pane, none
 * at the default. `mono`: the code face's families in order, unquoted, generics as they are.
 */
export type MetalLook = { plain: boolean; column?: number; mono?: string[] };

export type MetalReply = { resync?: boolean };
