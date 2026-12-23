// What a projection of one transcript row is: the rows it draws, and what a press in the app does.
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import type { Translate } from "../i18n";
import type { TranscriptView } from "../conversation/transcriptView";
import { chooseDisclosure, disclosureOpen, type DisclosureLinks } from "../conversation/transcriptDisclosureModel";
import type { ReferenceScope } from "../conversation/bareReferences";
import type { PreviewChips } from "../conversation/previewChipModel";
import type { WordOptions } from "../conversation/markdownReads";
import type { RenderPage } from "../conversation/renderCall";
import type { PromptContent } from "./md/prompt";
import type { MetalActions } from "./actions";
import type { ReactNode } from "react";
import type { AppRect } from "./appRect";
import type { MarkdownEnv } from "./md/reading";
import type { Words } from "./md/replies";
import type { MetalRow } from "./schema";
import type { Unread } from "./unread";
import type { Laid } from "./useEditing";
import type { Wraps } from "./wraps";

export type Tool = NonNullable<AcpmuxActivity["tool"]>;

/** What a turn's header, its footer and a render call's card read that changes as turns run, apart from the rest: only they are
 * redrawn. */
export type MetalTurnEnv = {
  /** The turn a footer may fork through (`TurnActions.fork`, `forkSeq`, `forkAny`). */
  forks: "any" | number | undefined;
  messages: boolean;
  /** Whether the chat can send a turn's prompt again (`TurnActions.canSendPromptAgain`). */
  sendsAgain: boolean;
  /** The chat waits on the person or its link is down: the running line says so (WorkingFor.tsx). */
  interrupted: boolean;
  /** The turn acpmux holds for capacity (capacityWait.ts). */
  capacityTurn: ((turnId: string | undefined) => boolean) | undefined;
  /** What follows a running line's time (workingForModel.ts `workingParts`). */
  workingLabels: string;
  /** Each render call's card, by its call (renderCall.ts `renderPages`). */
  renders: ReadonlyMap<string, RenderPage> | undefined;
};

/** What the words of replies and prompts are drawn from; another object when any of it changed. */
export type MetalMarkdown = {
  env: MarkdownEnv;
  reply: WordOptions;
  prompt: (row: AcpmuxRow) => PromptWords;
};

export type PromptWords = {
  /** What a copy writes. */
  text: string;
  options: WordOptions;
  /** What it draws, its chips open as `opens` says of each by its name. */
  drawn: (opens: (part: string) => boolean) => {
    /** How it folds: not at all, when it is taller than a folded prompt, or whatever it measures: it is so long that only
     * its start is drawn then. */
    folds: "never" | "tall" | "always";
    /** `folded`: as it is while the prompt is folded. */
    content: (folded: boolean) => PromptContent;
  };
};

/** The page state every row's words and open lines are read from, the same the components read. */
export type MetalEnv = {
  t: Translate;
  language: string;
  sessionId: string | undefined;
  view: TranscriptView;
  keepThoughts: boolean;
  cwd: string | undefined;
  clockOffset: number;
  readOnly: boolean;
  countsWork: boolean;
  turn: MetalTurnEnv;
  /** What the buttons under prompts and in footers are drawn from, apart from `turn`. */
  actions: MetalActions;
  /** The unread line that shows. */
  unread: Unread | undefined;
  /** Whether each kind of card wraps: only the open cards are redrawn as it changes. */
  wraps: Wraps;
  /** The pages the chat's running commands serve, by the call that started each: only those calls are redrawn as they change. */
  previews: PreviewChips | undefined;
  /** What `turnOpen` reads: another object when a turn's fold may have changed. */
  folds: unknown;
  turnOpen: (rowId: string) => boolean;
  toggleTurn: (rowId: string) => void;
  fork: ((throughSeq: number) => void) | undefined;
  /** Opens a prompt for typing in its place, or a turn's Timeline under its footer, which a press closes too. */
  lay: (what: Laid, row: AcpmuxRow) => void;
  /** The record transcript row `id` was made by (direct.ts `rowSeq`). */
  recordOf: (id: string) => number | undefined;
  /** Undefined while the app asks for a reply's source, not its Markdown as drawn. */
  markdown: MetalMarkdown | undefined;
  /** The turn a bare `#N` in row `at` of `rows` is read in, and the repository it is of without a scope. */
  scopeAt: (rows: readonly AcpmuxRow[], at: number) => ReferenceScope | null;
  /** What `scopeAt` reads: another object once a scope is another. */
  references: () => unknown;
  repositoryAt: (at: number) => string | undefined;
  now: () => number;
};

const BASE = [
  "t",
  "language",
  "sessionId",
  "view",
  "keepThoughts",
  "cwd",
  "clockOffset",
  "readOnly",
  "countsWork",
] as const;

/** Whether rows drawn with `a` read the same with `b`, but for the headers and footers `turn` is for. */
export const sameBase = (a: MetalEnv | undefined, b: MetalEnv): boolean =>
  a !== undefined && BASE.every((key) => a[key] === b[key]);

/** Whether the clipboard took what a press copies. */
export type Copying = Promise<boolean>;

/** Runs what pressing button `action` of row `id` runs in the page; `from`: where the app has it, for what opens under it. */
export type Press = (action: string, from?: AppRect) => Copying | void;

/** Presses the button named `label` in the row React has on screen. */
export function pressShown(rowId: string, label: string): void {
  const row = document.querySelector(`.acpmux-row[data-row-id="${CSS.escape(rowId)}"]`);
  const named = [...(row?.querySelectorAll<HTMLElement>("button") ?? [])].filter(
    (button) => button.getAttribute("aria-label") === label,
  );
  named.at(-1)?.click();
}

/**
 * A place for rows read from the row's own component (CapturedRow.tsx): `row` is what it draws.
 * `whole`: it is the transcript's row itself, so a press can go to the one React has on screen.
 */
export type Capture = {
  capture: string;
  row: AcpmuxRow;
  whole: boolean;
  /** What it draws, when that is a part of the row and not the row's component. */
  part?: ReactNode;
  run?: string[];
  scope?: ReferenceScope | null;
};

/** The rows in order, each one's presses by row id, and the Markdown they show. */
export type Drawn = {
  parts: (MetalRow | Capture)[];
  press: Map<string, Press>;
  words?: Omit<Words, "place">[];
};

export const nothing = (): Drawn => ({ parts: [], press: new Map() });

export const isCapture = (part: MetalRow | Capture): part is Capture => "capture" in part;

/** The action id every line's own disclosure has. */
export const TOGGLE = "toggle";

/** A disclosure as the components read it (`useTranscriptDisclosure`), and its toggle. */
export function disclosure(
  env: Pick<MetalEnv, "sessionId" | "view">,
  rowId: string,
  key: string,
  opens: boolean,
  links: DisclosureLinks = {},
  around: readonly string[] = [],
): { open: boolean; press: Press } {
  const session = env.view === "normal" ? env.sessionId : `${env.sessionId ?? ""}#${env.view}`;
  const open = disclosureOpen(session, key, opens, links);
  return {
    open,
    press: () => {
      const next = !disclosureOpen(session, key, opens, links);
      chooseDisclosure({ sessionId: session, key, next, rowId, links, around });
    },
  };
}

/** One in a message of the person's: the transcript draws those in no chat's scope and no view (MessageRow.tsx). */
export const messageDisclosure = (rowId: string, key: string) =>
  disclosure({ sessionId: undefined, view: "normal" }, rowId, key, false);

/** A line's, which the Verbose view opens. */
export const lineDisclosure = (
  env: MetalEnv,
  rowId: string,
  key: string,
  defaultOpen: boolean,
  links: DisclosureLinks,
  around: readonly string[],
) => disclosure(env, rowId, key, defaultOpen || env.view === "verbose", links, around);
