// One transcript row as the rows the app draws, by the functions its component reads (rows/registry.tsx).
// `undefined` is a kind with a card or context of its own: it is read from that component instead
// (captureRow.ts), so no component's rules are written twice here.
import { experimentArm } from "../../../experiments/experiment";
import { chiefPrompt } from "../conversation/chiefEnvelope";
import { renderCall } from "../conversation/renderCall";
import { hasTimestamp, timestampText } from "../conversation/timestamps";
import { toolRunSummary } from "../conversation/toolRunSummary";
import { turnCopyText } from "../conversation/turnCopy";
import {
  DATE,
  formatDuration,
  isEmptyFooter,
  isStopped,
  offersRetry,
  RENDER,
  turnTimeKey,
  workedCallsText,
  workedCountsText,
  workedLabel,
  workedMessagesText,
  WORKED,
  WORKING,
} from "../conversation/turns";
import { isVisiblyEmptyMessage } from "../conversation/visibleMessage";
import { workedLine } from "../conversation/workedLine.experiment";
import { canReadAloud, readAloud } from "../conversation/readAloud";
import { hasMessageMenuHost, openMessageMenu } from "../conversation/messageMenu";
import { hasPromptActions } from "../conversation/promptActions";
import { onlyQuietThoughts, SINCE_DIVIDER, type AcpmuxRow } from "../model";
import { copyMarkdownResult } from "../richClipboard";
import { rowKind } from "../virtualTranscriptModel";
import { addFork, addMark, Buttons, promptButtons } from "./actions";
import { standIn } from "./appRect";
import { chiefRows } from "./chiefPrompt";
import { nothing, pressShown, TOGGLE, type Drawn, type MetalEnv } from "./drawn";
import { drawWords } from "./promptWords";
import { projectTools } from "./projectTools";
import { noteUnder } from "./readRow";
import type { MetalNews, MetalRow } from "./schema";

const rows = (...parts: MetalRow[]): Drawn => ({ parts, press: new Map() });

/** Whether a prompt draws as a bubble at the right, which holds the date line over it. */
export const isBubble = (row: AcpmuxRow | undefined): boolean =>
  row?.kind === "user" && !(row.received || row.incoming || row.inboxThread) && !isVisiblyEmptyMessage(row);

/** `date`: the date row right before a bubble, drawn as part of it. */
/** `date`: the one over a prompt; `news`: what the unread line `row` says, `own` right under a message of the person's. */
export function projectRow(
  row: AcpmuxRow,
  env: MetalEnv,
  date?: AcpmuxRow,
  news?: MetalNews & { own: boolean },
): Drawn | undefined {
  switch (rowKind(row)) {
    case "user":
      return prompt(row, env, date);
    case "assistant":
      return isVisiblyEmptyMessage(row) ? nothing() : reply(row, env);
    case "activity":
      return onlyQuietThoughts(row) ? nothing() : projectTools(row, env);
    case DATE:
      return hasTimestamp(row.at)
        ? rows({ id: row.id, v: 0, k: "note", quiet: true, date: dateText(row, env) })
        : nothing();
    case SINCE_DIVIDER:
      return since(row, news);
    case WORKED:
      return row.turnPhase === "running" ? running(row, env) : worked(row, env);
    case WORKING:
      return running(row, env);
    case "turnSummary":
      return footer(row, env);
    case RENDER:
      return rendered(row, env);
    default:
      return undefined;
  }
}

/** A render call's card, the page's own (cards.ts); a call that changed an earlier one's page has none. */
function rendered({ id, items }: AcpmuxRow, { markdown, turn }: MetalEnv): Drawn | undefined {
  const tool = items?.[0]?.tool;
  if (!markdown || !tool) return undefined;
  const page = turn.renders?.get(tool.id);
  const call = page?.calls.at(-1) ?? renderCall(tool);
  if (!call || (page && page.first !== tool.id)) return nothing();
  const { title: text = "" } = call;
  const words = {
    id,
    text,
    content: [{ type: "card" as const, tool, call }],
    streaming: false,
    options: markdown.reply,
  };
  return { ...rows({ id, v: 0, k: "text" }), words: [words] };
}

/** The unread line while it shows, and the recap of what came under it, read from its card. */
function since(row: AcpmuxRow, news: (MetalNews & { own: boolean }) | undefined): Drawn {
  const { id, since } = row;
  const parts: Drawn["parts"] = [];
  if (news) {
    const { own, label, word } = news;
    parts.push({
      id: `${id}:new`,
      v: 0,
      k: "note",
      look: "new",
      quiet: true,
      label,
      word,
      ...(own && { trailing: true }),
    });
  }
  if (since?.recap) parts.push({ capture: id, row, whole: true });
  return { parts, press: new Map() };
}

function reply(row: AcpmuxRow, { markdown }: MetalEnv): Drawn {
  const { id, text = "", at: messageAt } = row;
  if (!markdown) return rows({ id, v: 0, k: "text", text: replyText(row) });
  const words = { id, text, streaming: row.streaming === true, messageAt, options: markdown.reply };
  return { ...rows({ id, v: 0, k: "text" }), words: [words] };
}

/** A Markdown reply draws no blank line or indent before its first word (MarkdownView's first block). */
function replyText(row: AcpmuxRow): string {
  return (row.text ?? "").replace(/^(?:[ \t]*\r?\n)+/, "").replace(/^ {1,3}(?=\S)/, "");
}

const dateText = (row: AcpmuxRow, env: MetalEnv) => timestampText(row.at, { now: env.now(), locale: env.language });

function prompt(row: AcpmuxRow, env: MetalEnv, date: AcpmuxRow | undefined): Drawn | undefined {
  if (isVisiblyEmptyMessage(row)) return nothing();
  if (!isBubble(row)) return undefined;
  const under = underBubble(row, env);
  const dated = date && hasTimestamp(date.at) ? { date: dateText(date, env) } : {};
  const chief = chiefPrompt(row);
  if (chief) {
    const { rows: own, press } = chiefRows(row, chief, env, dated);
    return { parts: [...own, ...under], press };
  }
  const bubble: MetalRow = { id: row.id, v: 0, k: "prompt", text: row.text ?? "", ...dated };
  const { editing } = env.actions;
  if (editing?.of === row.id)
    return { parts: [{ ...bubble, text: "", editing: { h: editing.h } }, ...under], press: new Map() };
  const words = env.markdown?.prompt(row);
  const buttons = hasPromptActions(row) ? promptButtons(row, words?.text ?? row.text ?? "", env) : undefined;
  if (buttons) bubble.buttons = buttons.list;
  // One that waits says so in the time's place, which its component knows (readRow.ts `status`).
  if (buttons) bubble.at = row.at;
  if (!words) return { parts: [bubble, ...under], press: new Map(buttons && [[row.id, buttons.press]]) };
  const { text, options } = words;
  const { content, press } = drawWords(bubble, row, words, env);
  return {
    parts: [bubble, ...under],
    press: new Map([
      [row.id, (action, from) => (buttons?.has(action) ? buttons.press(action, from) : press(action, from))],
    ]),
    words: [{ id: row.id, text, content, options, streaming: false, messageAt: row.at }],
  };
}

/** What stands under a prompt's bubble (MessageRow.tsx), read from its component where that says more than the row does. */
function underBubble(row: AcpmuxRow, { t }: MetalEnv): Drawn["parts"] {
  if (row.sentFrom || row.steer === "waiting" || row.failed || row.delivery !== undefined)
    return [{ capture: `${row.id}|status`, row, whole: true }];
  const { viaCli, agentText, status } = row;
  const notes = [
    viaCli && t("transcript.viaCli", { host: viaCli }),
    agentText &&
      (agentText.from ? t("transcript.agentTextNote", { name: agentText.from }) : t("transcript.agentTextNoteUnknown")),
    status,
  ];
  return notes
    .flatMap((label) => label || [])
    .map((label, at) => ({ v: 0, k: "note", ...noteUnder(row.id, at), label }));
}

/** "Working for 32s" over a running turn's work, its time ticked by the app (WorkingFor.tsx). */
function running(row: AcpmuxRow, env: MetalEnv): Drawn | undefined {
  if (env.turn.interrupted || row.doing || row.thinkingNow) return undefined;
  const { t } = env;
  const head: MetalRow = { id: row.id, v: 0, k: row.below ? "live" : "head", state: "running" };
  if (!row.below && row.durationMs !== undefined)
    head.label = t("turn.working", { time: formatDuration(Math.max(0, row.durationMs)) }) + env.turn.workingLabels;
  else {
    const [before = "", after = ""] = t("turn.working", { time: "\u0000" }).split("\u0000");
    head.clock = { before, after: after + env.turn.workingLabels, base: row.at };
  }
  if (row.foldOpen === undefined || row.below || row.foldEmpty) return rows(head);
  return folds(row, head, env);
}

function worked(row: AcpmuxRow, env: MetalEnv): Drawn | undefined {
  // The outcome arms' words are the component's.
  if (experimentArm(workedLine) !== "time" && row.workedRuns?.length) return undefined;
  const { t } = env;
  const work = row.workedRuns?.length ? toolRunSummary(t, row.workedRuns) : undefined;
  const counted =
    env.countsWork && !work && row.durationMs !== undefined && row.previous === undefined
      ? workedCountsText(t, row)
      : undefined;
  let label =
    row.previous !== undefined || row.durationMs === undefined
      ? workedLabel(t, row)
      : t(turnTimeKey(row), { time: formatDuration(row.durationMs) }) +
        (work || counted ? "" : workedCallsText(t, row)) +
        workedMessagesText(t, row);
  if (!label && !work && !counted) label = t("turn.workedUntimed");
  const names = counted?.text ?? work;
  if (names) label = label ? `${label} · ${names}` : names;
  const head: MetalRow = { id: row.id, v: 0, k: "head", label };
  if (counted?.failed) head.word = `(${t("tools.failedCount", { n: counted.failed })})`;
  if (row.workedAlone) head.alone = true;
  return row.foldEmpty ? rows(head) : folds(row, head, env);
}

/** A turn's header that opens its work, in the pane's own fold state. */
function folds(row: AcpmuxRow, head: MetalRow, env: MetalEnv): Drawn {
  head.toggle = TOGGLE;
  if (row.foldOpen ?? env.turnOpen(row.id)) head.open = true;
  return { parts: [head], press: new Map([[row.id, () => env.toggleTurn(row.id)]]) };
}

/** An ended turn's buttons (TurnFooter). A failed or stopped one, or one with a card, is read from it. */
function footer(row: AcpmuxRow, env: MetalEnv): Drawn | undefined {
  const failed = row.status === "failed" || row.status === "error";
  if (failed || row.githubConnect || isStopped(row) || env.turn.capacityTurn?.(row.turnId)) return undefined;
  const { t } = env;
  const copy = row.turnCopy ? turnCopyText(t, row.turnCopy) : row.text;
  if (row.toolCount === 0 && !row.text && !copy && !row.turnWork?.length && !row.changedFiles) return nothing();
  // It has no line: its buttons come over the gap under the pointer.
  const quiet = isEmptyFooter(row);
  const buttons = new Buttons();
  const foot: MetalRow = { id: row.id, v: 0, k: "footer", ...(quiet && { quiet }) };
  if (!env.turn.messages) {
    if (copy) buttons.add({ id: "copy", icon: "action.copy", label: t("turn.copy") }, () => copyMarkdownResult(copy));
    const { seq, text } = row;
    const { forks } = env.turn;
    if (seq !== undefined && forks !== undefined && !env.readOnly)
      addFork(buttons, env, seq, forks === "any" || forks === seq ? undefined : t("turn.forkLatestOnly"));
    addMark(buttons, env, row.id);
    if (row.turnWork?.length) {
      const open = env.actions.editing?.of === row.id;
      const label = t(open ? "turn.timeline.hide" : "turn.timeline.show");
      buttons.add({ id: "timeline", icon: "time.waiting", label }, () => env.lay("timeline", row));
    }
    if (text && canReadAloud()) {
      const on = env.actions.reading === row.id;
      const label = t(on ? "message.stopReading" : "message.readAloud");
      buttons.add({ id: "speak", icon: "media.audio", label, ...(on && { on }) }, () =>
        readAloud(row.id, text, env.language),
      );
    }
    const again =
      !quiet && env.turn.sendsAgain && (row.status === undefined || row.status === "completed") && offersRetry(row);
    if (((text && row.answerId) || again) && hasMessageMenuHost() && !env.readOnly) {
      const label = t("message.moreMenu");
      buttons.add({ id: "more", icon: "action.more", label, menu: true }, (from) => {
        if (from) openMessageMenu(row.answerId ?? row.id, standIn(from));
        else pressShown(row.id, label);
      });
    }
    foot.at = row.at;
  }
  if (buttons.list.length) foot.buttons = buttons.list;
  return { parts: [foot], press: new Map([[row.id, buttons.press]]) };
}
