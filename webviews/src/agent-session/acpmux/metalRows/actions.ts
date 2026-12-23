// The buttons under a prompt and a footer's Pin for the app, as UserBubble.tsx and MessageActions.tsx draw them, and what
// they are drawn from besides their row: as a turn ends or a mark is set, only the rows it is about are drawn again.
import type { ChiefFace } from "../chiefFace";
import { chiefPrompt } from "../conversation/chiefEnvelope";
import { forkWithFeedback } from "../conversation/messageActionsModel";
import { openForkMenu } from "../conversation/messageMenu";
import { promptActions, type ActionTurns, type PromptActions } from "../conversation/promptActions";
import type { AcpmuxRow } from "../model";
import { copyMarkdownResult } from "../richClipboard";
import { markSeq, toggleMark } from "../threadMinimap/bookmarks";
import type { Copying, MetalEnv, Press } from "./drawn";
import { standIn, type AppRect } from "./appRect";
import type { MetalButton } from "./schema";
import type { EditBox } from "./useEditing";

/** Another object when any of it changed. */
export type MetalActions = {
  turns: ActionTurns;
  /** The session whose records can be marked, and those that are; undefined where none can be. */
  marks: { session: string; on: ReadonlySet<number> } | undefined;
  /** The message being read aloud. */
  reading: string | undefined;
  /** The look says when a message was sent. */
  times: boolean;
  /** What is laid over the rows. */
  editing: EditBox | undefined;
  /** The Chief that sent this chat's prompts for the person, and what is known of it. */
  chief: { id: string; face: ChiefFace | undefined };
};

const OFFERS = [
  "through",
  "keepsEdit",
  "forkThrough",
  "forksLater",
  "keepsFork",
] as const satisfies (keyof PromptActions)[];

const isMarked = ({ marks }: MetalActions, seq: number | undefined) => seq !== undefined && marks?.on.has(seq) === true;

/** Whether the buttons of `row` are the same with `now` as with `was`. */
export function sameActions(row: AcpmuxRow, was: MetalActions, now: MetalActions): boolean {
  if (was === now || (row.kind !== "user" && row.kind !== "turnSummary")) return true;
  if (was.times !== now.times || was.marks?.session !== now.marks?.session) return false;
  if (was.marks !== now.marks) {
    const seq = markSeq(row.id);
    if (isMarked(was, seq) !== isMarked(now, seq)) return false;
  }
  const [box, next] = [was, now].map(({ editing }) => (editing?.of === row.id ? editing.h : undefined));
  if (box !== next) return false;
  if (row.kind === "turnSummary") return (was.reading === row.id) === (now.reading === row.id);
  if (was.chief !== now.chief && chiefPrompt(row)) return false;
  if (was.turns === now.turns) return true;
  const [before, after] = [promptActions(row, was.turns), promptActions(row, now.turns)];
  return OFFERS.every((key) => before[key] === after[key]);
}

type Run = (from?: AppRect) => Copying | void;

/** Buttons in their order, and what a press of each runs. */
export class Buttons {
  readonly list: MetalButton[] = [];
  private readonly runs = new Map<string, Run>();

  add(button: MetalButton, run?: Run): void {
    this.list.push(button);
    if (run && !button.disabled) this.runs.set(button.id, run);
  }

  /** Runs `action` when it is one of them. */
  readonly press: Press = (action, from) => this.runs.get(action)?.(from);

  has = (action: string): boolean => this.runs.has(action);
}

/** Fork from here; with Option down the app says where the button is, and it opens the places to fork to under it. */
export function addFork(buttons: Buttons, env: MetalEnv, seq: number | undefined, unavailable?: string): void {
  const { t } = env;
  const button = { id: "fork", icon: "agent.fork", label: t("turn.fork") };
  if (seq === undefined || unavailable !== undefined)
    return buttons.add({ ...button, disabled: true, ...(unavailable && { tip: unavailable }) });
  buttons.add({ ...button, help: t("turn.forkDetail") }, (from) => {
    if (from && openForkMenu(seq, standIn(from))) return;
    void forkWithFeedback(seq, () => env.fork?.(seq));
  });
}

/** The mark of a message, a prompt's bookmark and a reply's pin; none where acpmux keeps none for it. */
export function addMark(buttons: Buttons, env: MetalEnv, rowId: string): void {
  const { marks } = env.actions;
  const seq = markSeq(rowId);
  if (!marks || seq === undefined) return;
  const on = marks.on.has(seq);
  const bookmark = rowId.startsWith("user-");
  const word = bookmark
    ? on
      ? "minimap.bookmarkRemove"
      : "minimap.bookmarkAdd"
    : on
      ? "message.unpin"
      : "message.pin";
  buttons.add(
    {
      id: bookmark ? "bookmark" : "pin",
      icon: bookmark ? "tabgroup.save" : "action.pin",
      label: env.t(word),
      ...(on && { on }),
    },
    () => toggleMark(marks.session, seq),
  );
}

/** What the row under a prompt's bubble has; `text` is what its Copy writes. */
export function promptButtons(row: AcpmuxRow, text: string, env: MetalEnv): Buttons {
  const { t, readOnly, actions } = env;
  const buttons = new Buttons();
  const { through, keepsEdit, forkThrough, forksLater, keepsFork } = promptActions(row, actions.turns);
  buttons.add({ id: "copy", icon: "action.copy", label: t("turn.copy") }, () => copyMarkdownResult(text));
  const edit = { id: "edit", icon: "action.edit", label: t("message.edit") };
  if (through !== undefined) buttons.add(edit, () => env.lay("edit", row));
  else if (keepsEdit) buttons.add({ ...edit, disabled: true, tip: t("turn.afterTurnEnds") });
  if (!readOnly) {
    if (forkThrough !== undefined) addFork(buttons, env, forkThrough);
    else if (forksLater) addFork(buttons, env, undefined, t("turn.forkLatestOnly"));
    else if (keepsFork) addFork(buttons, env, undefined, t("turn.afterTurnEnds"));
  }
  addMark(buttons, env, row.id);
  return buttons;
}

/** Those under a prompt the Chief sent (MessageActions.tsx `PromptActions`). */
export function chiefButtons(row: AcpmuxRow, text: string, env: MetalEnv): Buttons {
  const buttons = new Buttons();
  buttons.add({ id: "copy", icon: "action.copy", label: env.t("turn.copy") }, () => copyMarkdownResult(text));
  addMark(buttons, env, row.id);
  return buttons;
}
