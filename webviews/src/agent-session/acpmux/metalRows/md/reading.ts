// What words are read with: the pane's state its chips are drawn from, and a note of every answer they were
// decided by, so that an answer that comes later reads again only the words it changes.
import type { MarkdownPlace } from "../../conversation/markdownReads";
import type { Translate } from "../../i18n";
import type { SessionHoverStore } from "../../started/sessionHover";
import type { Subsessions } from "../../subagents/subsessions";
import type { FileKindIconArm } from "../../chips/fileKindIconModel";
import type { Cards } from "../cards";
import type { Charts } from "../charts";
import type { Clips } from "../clips";
import type { Pictures } from "../pictures";

/** The pane's state every chip reads: what their components take from context. */
export type MarkdownEnv = {
  t: Translate;
  readOnly: boolean;
  /** The chats this reader may open, and the open chats' cards. */
  subsessions: Subsessions | null;
  sessions: SessionHoverStore | undefined;
  /** A document opens in the side panel. */
  opensPanel: boolean;
  fileIcon: FileKindIconArm;
} & OwnMedia;

/** What the page draws, or reads the bytes of, for the app: the pictures and the clips the prompts sent, the charts, and the cards
 * that are its own. */
export type OwnMedia = { pictures: Pictures; clips: Clips; charts: Charts; cards: Cards };

type Answer = { now: () => unknown; was: unknown };

export class Reading {
  private readonly answers: Answer[] = [];
  /** Asks for the answers it did without. */
  readonly asks: (() => void)[] = [];

  constructor(
    readonly env: MarkdownEnv,
    readonly place: MarkdownPlace,
  ) {}

  /** What `now` says now, a value compared by identity. */
  answer<Value>(now: () => Value): Value {
    const was = now();
    this.answers.push({ now, was });
    return was;
  }

  /** Whether every answer is still what it was. */
  get stands(): boolean {
    return this.answers.every(({ now, was }) => now() === was);
  }

  /** Whether another answer could change it. */
  get waits(): boolean {
    return this.answers.length > 0;
  }
}
