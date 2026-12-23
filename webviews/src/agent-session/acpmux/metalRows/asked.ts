// Whether the app asks for this transcript's drawn rows (its Metal transcript is on, in a DEBUG or
// bench build): `data-metal-rows="page"` on the document, which the app sets before the page loads or
// while it runs, then sends `cmux-metal-rows`; `"page md"` when it draws a reply's parsed Markdown
// (md/schema.ts), else a reply is its source. The same event with a detail is a press in the app, `{id, action, from?}`,
// where its reader is, `{following}`, `{reader}` and `{top, within}`, the blocks of code it wants the colours of, `{ink}`, the
// pictures it wants, `{pics}`, the equations, `{math}`, a right-click, `{menu}`, the box it left for the editor of a prompt,
// `{editing}`, those it left for the cards the page draws, `{live}`, where the unread line is, `{unread}`, which link or chip the
// pointer is on, `{hover}`, or what is done to a comment on a reply's words: `{annotate}`, `{note}`, `{noted}` and `{noteAside}`.
import { appRect, type AppRect } from "./appRect";

export const METAL_ROWS_EVENT = "cmux-metal-rows";

export type MetalPress = {
  id: string;
  action: string;
  /** Where the app has the button: of one that opens a menu, and of Fork with Option down. */
  from?: AppRect;
};
/** A block of code: row `id`'s at place `at` of its Markdown, "" for the whole of a `diff`. */
export type InkAsk = { id: string; at: string };
/** An equation as a row has it; `block`: on a line of its own. */
export type MathAsk = { tex: string; block?: true };

/** A right-click on row `id`: on the block at `at` of it, on what `press` presses, inside the text `selected`. */
export type MenuAsk = { id: string; at?: string; press?: string; selected?: string };
/** Words of row `id` to comment on, by their places in its Markdown (md/offsets.ts), and as a copy writes them. */
export type AnnotateAsk = { id: string; from: number; to: number; text: string };
/**
 * Where the words of the open comment `id` are, in page px: their box, their mark's centre, the lines near them, what shows of
 * the transcript (`band` down, `side` across), and the top of all of it, which moves as the reader scrolls.
 */
export type NoteAt = {
  id: string;
  sel: AppRect;
  mark: readonly [x: number, y: number];
  lines: readonly AppRect[];
  band: readonly [top: number, bottom: number];
  side: readonly [left: number, right: number];
  origin: number;
};
/** A press on the transcript beside the open comment's editor: on the mark of comment `id`, on a reply, or elsewhere. */
export type NoteAside = { on: "reply" | "mark" | "other"; id?: string };

/** A link or a chip of row `id`: what `press` presses there, its box, and how far down the words it is among go, in page px. */
export type HoverPlace = { id: string; key: string; press: string; from: AppRect; foot: number };
/**
 * Where the pointer is on the app's transcript, what it is `on` there, and where what a `card` is up for is now. `still`: it did not
 * move, what is under it did.
 */
export type HoverAsk = {
  x: number;
  y: number;
  down?: true;
  still?: true;
  on?: HoverPlace | undefined;
  card?: HoverPlace | undefined;
};

/** A box the app left for the page: that of row `id` (`editing`), or of card `id` (`live`). Its left, top and width, in page px. */
export type EditingAt = { id: string; x: number; y: number; w: number };
/** Where the cards near the reader stand now that the transcript does, down the transcript; `n` is another each time. */
export type CardsAt = { n: number; at: EditingAt[] };

const asked = (): string[] => globalThis.document?.documentElement.dataset.metalRows?.split(" ") ?? [];

export const metalRowsAsked = (): boolean => asked().includes("page");
export const metalMarkdownAsked = (): boolean => asked().includes("md");

let following: boolean | undefined;
let reader: string | undefined;
const hear = (event: Event) => {
  const said = (event as CustomEvent<unknown>).detail as { following?: unknown; reader?: unknown } | null | undefined;
  if (typeof said?.following === "boolean") following = said.following;
  if (typeof said?.reader === "string") reader = said.reader;
};

/// Whether the app's transcript is at the chat's end and stays there; undefined until the app says.
export const appFollowing = (): boolean | undefined => following;

/// Where Find starts while the app alone draws the transcript, `null` at the chat's end, else by the transcript row its
/// reader is on; undefined: the page's own transcript is what they read.
export function appFindAnchor(): { rowId: string | null; visibleRowIds: null } | null | undefined {
  const only = globalThis.document?.documentElement.dataset.metalTranscript === "solo";
  if (!only || !metalRowsAsked() || following === undefined) return undefined;
  return following ? null : { rowId: reader ?? null, visibleRowIds: null };
}

export function subscribeMetalRows(listener: () => void): () => void {
  // Adding it again is nothing: it is one function, heard before every listener after it.
  window.addEventListener(METAL_ROWS_EVENT, hear);
  window.addEventListener(METAL_ROWS_EVENT, listener);
  return () => window.removeEventListener(METAL_ROWS_EVENT, listener);
}

const onAsk = (hear: (detail: Record<string, unknown>) => void) => {
  const listener = (event: Event) => {
    const { detail } = event as CustomEvent<unknown>;
    if (typeof detail === "object" && detail !== null) hear(detail as Record<string, unknown>);
  };
  window.addEventListener(METAL_ROWS_EVENT, listener);
  return () => window.removeEventListener(METAL_ROWS_EVENT, listener);
};

export const onMetalPress = (run: (press: MetalPress) => void): (() => void) =>
  onAsk(({ id, action, from }) => {
    const at = appRect(from);
    if (typeof id === "string" && typeof action === "string") run({ id, action, ...(at && { from: at }) });
  });

/// Where the app's view is as its reader moves it: how far its top is under the layout's top of a row of the transcript (less than
/// nothing: over it), `null` once it is at the chat's end.
export type AppView = { rowId: string; within: number };
export const onMetalView = (run: (view: AppView | null) => void): (() => void) =>
  onAsk(({ top, within, following }) => {
    if (following === true) run(null);
    else if (typeof top === "string") run({ rowId: top, within: typeof within === "number" ? within : 0 });
  });

/// The blocks the app wants the colours of now, the nearest to its reader first.
export const onMetalInk = (run: (wanted: InkAsk[]) => void): (() => void) =>
  onAsk(({ ink }) => {
    if (!Array.isArray(ink)) return;
    const asks = ink as Partial<InkAsk>[];
    run(asks.flatMap(({ id, at }) => (typeof id === "string" && typeof at === "string" ? [{ id, at }] : [])));
  });

/// The pictures the app wants now, by the ids its rows have them by, the nearest first.
export const onMetalPics = (run: (wanted: string[]) => void): (() => void) =>
  onAsk(({ pics }) => {
    if (Array.isArray(pics)) run(pics.filter((id): id is string => typeof id === "string"));
  });

const text = (value: unknown): string | undefined => (typeof value === "string" ? value : undefined);

export const onMetalMenu = (run: (asked: MenuAsk) => void): (() => void) =>
  onAsk(({ menu }) => {
    if (typeof menu !== "object" || menu === null) return;
    const { id, at, press, selected } = menu as Record<string, unknown>;
    if (typeof id === "string") run({ id, at: text(at), press: text(press), selected: text(selected) });
  });

/// The place of the box the app left, after each frame that moved it; undefined while the app has
/// not its row.
export const onMetalEditing = (run: (at: EditingAt | undefined) => void): (() => void) =>
  onAsk(({ editing }) => {
    const at = boxAt(editing);
    if (at || editing === null) run(at);
  });

function boxAt(value: unknown): EditingAt | undefined {
  const { id, x, y, w } = (value ?? {}) as Partial<EditingAt>;
  return typeof id === "string" && [x, y, w].every(Number.isFinite) ? { id, x: x!, y: y!, w: w! } : undefined;
}

/// The places of the page's own cards, each time the transcript came to rest. As it starts to move the app only shuts its view
/// over them (`rests: false`): they stay as they are.
export const onMetalLive = (run: (said: CardsAt) => void): (() => void) =>
  onAsk(({ live }) => {
    const { n, rests, at } = (live ?? {}) as { n?: unknown; rests?: unknown; at?: unknown };
    if (typeof n === "number" && rests === true && Array.isArray(at))
      run({ n, at: at.flatMap((one) => boxAt(one) ?? []) });
  });

export const onMetalAnnotate = (run: (asked: AnnotateAsk) => void): (() => void) =>
  onAsk(({ annotate }) => {
    if (typeof annotate !== "object" || annotate === null) return;
    const { id, from, to, text: words } = annotate as Partial<AnnotateAsk>;
    if (typeof id === "string" && Number.isInteger(from) && Number.isInteger(to) && typeof words === "string")
      run({ id, from: from!, to: to!, text: words });
  });

/// A press on the mark of a comment.
export const onMetalNote = (run: (id: string) => void): (() => void) =>
  onAsk(({ note }) => {
    const { id } = (note ?? {}) as { id?: unknown };
    if (typeof id === "string") run(id);
  });

const pair = (value: unknown): value is readonly [number, number] =>
  Array.isArray(value) && value.length === 2 && value.every(Number.isFinite);

/// Where the open comment's words are, after each frame that moved them; undefined while they are out of sight.
export const onMetalNoted = (run: (at: NoteAt | undefined) => void): (() => void) =>
  onAsk(({ noted }) => {
    if (noted === null) return run(undefined);
    if (typeof noted !== "object") return;
    const { id, sel, mark, lines, band, side, origin } = noted as Record<string, unknown>;
    const box = appRect(sel);
    if (typeof id !== "string" || !box || !pair(mark) || !pair(band) || !pair(side) || !Number.isFinite(origin)) return;
    const near = Array.isArray(lines) ? lines.map(appRect).filter((line) => line !== undefined) : [];
    run({ id, sel: box, mark, lines: near, band, side, origin: origin as number });
  });

export const onMetalNoteAside = (run: (press: NoteAside) => void): (() => void) =>
  onAsk(({ noteAside }) => {
    const { on, id } = (noteAside ?? {}) as Partial<NoteAside>;
    if (on === "reply" || on === "mark" || on === "other") run({ on, id: text(id) });
  });

const hoverPlace = (value: unknown): HoverPlace | undefined => {
  const { id, key, press, from, foot } = (value ?? {}) as Record<string, unknown>;
  const box = appRect(from);
  if (typeof id !== "string" || typeof key !== "string" || typeof press !== "string") return undefined;
  return box && Number.isFinite(foot) ? { id, key, press, from: box, foot: foot as number } : undefined;
};

/// The pointer as it comes on a link or a chip, leaves it or presses there, and each of its moves while a card is up;
/// `null` as the reader scrolls.
export const onMetalHover = (run: (at: HoverAsk | null) => void): (() => void) =>
  onAsk(({ hover }) => {
    if (hover === null) return run(null);
    const { x, y, down, still, on, card } = (hover ?? {}) as Record<string, unknown>;
    if (!Number.isFinite(x) || !Number.isFinite(y)) return;
    const how = {
      ...(down === true && { down: true as const }),
      ...(still === true && { still: true as const }),
    };
    run({ x: x as number, y: y as number, ...how, on: hoverPlace(on), card: hoverPlace(card) });
  });

/// Where the unread line is, each time that changed: on the app's screen, over it or under it.
export const onMetalUnread = (run: (side: "in" | "above" | "below") => void): (() => void) =>
  onAsk(({ unread }) => {
    if (unread === "in" || unread === "above" || unread === "below") run(unread);
  });

/// The equations the app wants laid out now, the nearest first.
export const onMetalMath = (run: (wanted: MathAsk[]) => void): (() => void) =>
  onAsk(({ math }) => {
    if (!Array.isArray(math)) return;
    const asks = math as { tex?: unknown; block?: unknown }[];
    run(asks.flatMap(({ tex, block }) => (typeof tex === "string" ? [{ tex, ...(block === true && { block }) }] : [])));
  });
