// A reply's Markdown as the page draws it, for the app's Metal transcript: the parsed blocks and, in them, the
// words with their styles and chips. The app parses nothing. Its Swift reader is CmuxNextAgentPane
// `MetalTranscript/AgentPaneMetalPageMarkdown.swift`.
import type { MetalButton } from "../schema";

/** Words in one style. A plain string is text in the block's own style; "\n" is a line break. */
export type MetalSpan =
  | string
  | {
      /** The words as drawn: a chip's label, without its icon. */
      t: string;
      /** The label's own spans, when its words are not all plain. */
      l?: MetalSpan[];
      /** 1 bold + 2 italic + 4 struck + 8 inline code. */
      f?: number;
      href?: string;
      /** What a copy writes, when it is not the words. */
      copy?: string;
      chip?: MetalChip;
      /** The glyph before the words: `data-icon`, "github", "arxiv", or `agent:NAME`. */
      icon?: string;
      /** Quieter words after `t`: a link's machine, a foreign file's note. */
      after?: string;
      /** A path chip's whole path, for its menu and its drag. */
      path?: string;
      /** The action a click sends back (press.ts), when the page handles it. */
      press?: string;
      title?: string;
      /** Inline math: `t` is its source as written. `block`: centred on its own line. */
      tex?: string;
      block?: true;
      /** A checked claim's words. */
      claim?: "backed" | "failed" | "none";
      /** A written time, epoch ms. */
      at?: number;
      /** A picture in the middle of a line. */
      pic?: MetalPicture;
      /** What a prompt has at this place in its words; `t` is "". */
      piece?: MetalPiece;
    };

/** A string when all of it is plain. */
export type MetalInline = string | MetalSpan[];

export type MetalChip =
  | "path"
  | "outside"
  | "elsewhere"
  | "web"
  | "ref"
  | "app"
  | "place"
  | "session"
  | "helper"
  | "foreign"
  | "image"
  | "file"
  | "ask"
  | "note"
  | "sha"
  | "annotation"
  | "time"
  | "skill"
  | "tool";

/** A picture or a clip as it stands now. The app loads its bytes itself, by `src`. */
export type MetalPicture = {
  /** As written; a data URL only when the reply holds one. "" with an `id`. */
  src: string;
  /** One the app asks for by this, as for a prompt's: a call returned its bytes. */
  id?: string;
  alt: string;
  /** Drawn under it. */
  cap?: string;
  path?: string;
  kind?: "video" | "audio";
  w?: number;
  h?: number;
  /**
   * Absent: load it and draw it. `wait`: where it is is not known yet. `card`: it is not shown, `name` and `after`
   * are, and `word` opens it (`press`) when it can be. `load`: a click on `word` loads it. `none`: only its room is kept.
   */
  as?: "wait" | "card" | "load" | "none";
  name?: string;
  after?: string;
  word?: string;
  press?: string;
};

/**
 * Something sent with a prompt. `w`, `h`: the box it is drawn in, in points; a narrower line shows it smaller, whole.
 * - `pic`: a picture, whose bytes the app asks for by `id`. `label` is its tooltip, `press` opens the page's viewer on it.
 *   `failed`: it cannot be drawn, `label` says so in its box, and `word` tries again (`press`) when that can help.
 * - `clip`: a video by its first frame, asked for as a picture is; no `id` while there is none. `time` is its length, `title`
 *   its tooltip, and `press` opens the page's player. `word`: nothing could play it, in place of the play glyph.
 * - `file`: its chip. Its name is `head` and `tail`, and only `head` is cut; `after` is its size. Only one with no file behind
 *   it has a `press`: it opens to its words, a `paste` after its line.
 * - `pick`: something picked on a page, alone in its strip: `n` its number there, else the pointer's icon. `head` is bold,
 *   `tail` the rest of that row, `after` the row under it. A press opens the `report` it went as, and `less` closes it.
 * - `notes`: the response annotations sent with it, alone in the first band.
 */
export type MetalPiece =
  | {
      p: "pic";
      id: string;
      w: number;
      h: number;
      label: string;
      press?: string;
      as?: "failed";
      word?: string;
      badge?: MetalBadge;
    }
  | {
      p: "clip";
      id?: string;
      w: number;
      h: number;
      label: string;
      title: string;
      time?: string;
      word?: string;
      press: string;
    }
  | {
      p: "file";
      icon: "doc" | "folder" | "key" | "archive";
      head: string;
      tail?: string;
      after?: string;
      title: string;
      badge?: MetalBadge;
      press?: string;
      open?: true;
    }
  | {
      p: "pick";
      icon?: "pick";
      n?: string;
      head: string;
      tail?: string;
      after: string;
      press: string;
      open?: true;
      report?: string;
      less?: string;
    }
  | { p: "notes"; label: string };

/**
 * Pieces with no place in the words: a wrapping row, its bottoms in line. `look`: whose gaps and margins it has.
 * - `images`: conversation.css `.cv-user__images`.
 * - `files`: `.cv-user__files`.
 * - `placed`: `.cv-user__inline-strip`, whose pieces keep the room around them that they have in a line.
 * - `picks`: one pick, between the prompt's blocks and in its fold.
 */
export type MetalBand = { look: "images" | "files" | "placed" | "picks"; pieces: MetalPiece[] };

/** The app a piece came from: its icon, asked for as a picture's bytes are, at the piece's top right corner. */
export type MetalBadge = { id: string; title: string };

/**
 * A chart's or a diagram's card (conversation/DiagramBlock.tsx): `label` on its bar, and its picture under that, which the
 * app asks for by `pic` as for a prompt's (`{pics}`): another id once its source or the theme is another. `w`, `h`: the box
 * it is drawn in, in px, before the card makes it narrower; none while nobody knows. `code`: the source shows in its place.
 * `error`: why there is no picture, over the source. `tools`: the bar's buttons (`block:PLACE:ID`); a click on the picture
 * is `expand`'s.
 */
export type MetalChart = {
  label: string;
  pic: string;
  w?: number;
  h?: number;
  code?: true;
  error?: string;
  tools?: MetalButton[];
};

/**
 * A card the page draws itself, over the room the app keeps for it (AppCards.tsx). `id`: the same while its row, its place there
 * and its source are. `h`: its height without what stands around it, in px at Interface Size 1: a guess until it was drawn once.
 */
export type MetalLive = { id: string; h: number };

export type MetalListItem = { i: MetalInline; task?: boolean; c?: MetalBlock[] };

export type MetalBlock =
  | { b: "p"; i: MetalInline }
  | { b: "h"; n: 1 | 2 | 3 | 4; i: MetalInline }
  | { b: "hr" }
  | { b: "q"; c: MetalBlock[] }
  /** `n`: the first number; none for bullets. */
  | { b: "l"; n?: number; items: MetalListItem[] }
  /** No `head`: every heading is blank, and no header row is drawn. */
  | { b: "t"; align?: ("l" | "c" | "r" | null)[]; head?: MetalInline[]; rows: MetalInline[][] }
  /** `code`: exactly the lines drawn. `wrap`: it has a Wrap lines button. `panel`: it opens in the side panel. */
  | {
      b: "c";
      lang: string;
      code: string;
      open?: true;
      label?: string;
      wrap?: false;
      panel?: true;
      as?: "plain" | "tree" | "chart" | "preview" | "render" | "tour" | "video";
      /** Of a `preview`, a `render`, a `tour` or a `video` (a web video alone on its line, `code` its address) the page draws a
       * card for; `label` is its title. A render call's has no `code`: a copy writes the `label`. */
      live?: MetalLive;
      /** Of a `chart`: its card, whose source the block itself is (its `label` and `wrap` are the source's). */
      chart?: MetalChart;
    }
  | { b: "m"; tex: string }
  | { b: "i"; items: MetalPicture[]; compare?: true }
  /** The footnotes, in their drawn order; no `n` for one nothing refers to. */
  | { b: "f"; items: { n?: number; i: MetalInline }[] }
  /** Words of a prompt as they were typed, not Markdown: every space and line break is drawn. */
  | { b: "w"; i: MetalInline }
  /**
   * What a call found, in a `found` row (conversation/FileResultCard.css). Its file is `t` under `icon`, `path` is the tooltip,
   * and a click opens it (`block:PLACE:open`) when it `opens`.
   * `peek`: the file's lines from line `from` on, numbered, in a card with `range` ("Lines 12-40") and Copy (`block:PLACE:copy`)
   * in its header; over 8 lines it scrolls in its box. Its colours are asked for as a fence's.
   * `hits`: a file of a search, by its `count` when the search only counted, and the `lines` it matched, `n` their numbers;
   * `block:PLACE:open:INDEX` opens it at one.
   */
  | { b: "peek"; icon: string; t: string; path: string; opens?: true; range: string; from: number; code: string }
  | {
      b: "hits";
      icon: string;
      t: string;
      path: string;
      opens?: true;
      count?: number;
      lines: { n?: number; t: string }[];
    }
  /** What another agent wrote and the person pasted, under `label`, or the words of an opened text file. Drawn as `w` is. */
  | { b: "paste"; label?: string; t: string }
  /** At the end of a prompt's bubble, from its left edge, out of the prompt's fold; but for its picks. */
  | ({ b: "strip" } & MetalBand);
