// One transcript row as the rows the app draws, by the functions its component reads (rows/registry.tsx).
// `undefined` is a kind with a card or context of its own: it is read from that component instead
// (captureRow.ts), so no component's rules are written twice here.
import { experimentArm } from "../../../experiments/experiment";
import { chiefEnvelope } from "../conversation/chiefEnvelope";
import { hasTimestamp, timestampText } from "../conversation/timestamps";
import { toolRunSummary } from "../conversation/toolRunSummary";
import { turnCopyText } from "../conversation/turnCopy";
import {
  DATE,
  formatDuration,
  isEmptyFooter,
  isStopped,
  offersRetry,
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
import { forkWithFeedback } from "../conversation/messageActionsModel";
import { canReadAloud, readAloud } from "../conversation/readAloud";
import { hasMessageMenuHost } from "../conversation/messageMenu";
import { onlyQuietThoughts, type AcpmuxRow } from "../model";
import { copyMarkdownResult } from "../richClipboard";
import { rowKind } from "../virtualTranscriptModel";
import { nothing, pressShown, TOGGLE, type Drawn, type MetalEnv } from "./drawn";
import { drawWords } from "./promptWords";
import { projectTools } from "./projectTools";
import { noteUnder } from "./readRow";
import type { MetalButton, MetalRow } from "./schema";

const rows = (...parts: MetalRow[]): Drawn => ({ parts, press: new Map() });

/** Whether a prompt draws as the person's bubble, which holds the date line over it. */
export const isBubble = (row: AcpmuxRow | undefined): boolean =>
  row?.kind === "user" &&
  !(row.received || row.incoming || row.inboxThread || row.from === "chief" || chiefEnvelope(row.text)) &&
  !isVisiblyEmptyMessage(row);

/** `date`: the date row right before a bubble, drawn as part of it. */
export function projectRow(row: AcpmuxRow, env: MetalEnv, date?: AcpmuxRow): Drawn | undefined {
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
    case WORKED:
      return row.turnPhase === "running" ? running(row, env) : worked(row, env);
    case WORKING:
      return running(row, env);
    case "turnSummary":
      return footer(row, env);
    default:
      return undefined;
  }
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
  const bubble: MetalRow = { id: row.id, v: 0, k: "prompt", text: row.text ?? "" };
  if (date && hasTimestamp(date.at)) bubble.date = dateText(date, env);
  const under = underBubble(row, env);
  const words = env.markdown?.prompt(row);
  if (!words) return { parts: [bubble, ...under], press: new Map() };
  const { text, options } = words;
  const { content, press } = drawWords(bubble, row, words, env);
  return {
    parts: [bubble, ...under],
    press: new Map([[row.id, press]]),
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
  const buttons: MetalButton[] = [];
  const runs = new Map<string, () => void>();
  if (!isEmptyFooter(row) && !env.turn.messages) {
    // `run` defaults to the button React drew for the row, whose panel or menu opens on it.
    const button = (id: string, icon: string, label: string, run = () => pressShown(row.id, label)) => {
      buttons.push({ id, icon, label });
      runs.set(id, run);
    };
    if (copy) button("copy", "action.copy", t("turn.copy"), () => void copyMarkdownResult(copy));
    const { seq, text } = row;
    if (seq !== undefined && env.turn.forks !== undefined) {
      button("fork", "agent.fork", t("turn.fork"), () => void forkWithFeedback(seq, () => env.fork?.(seq)));
      if (env.turn.forks !== "any" && env.turn.forks !== seq) buttons.at(-1)!.disabled = true;
    }
    if (row.turnWork?.length) button("timeline", "time.waiting", t("turn.timeline.show"));
    if (text && canReadAloud())
      button("speak", "media.audio", t("message.readAloud"), () => readAloud(row.id, text, env.language));
    const again = env.turn.sendsAgain && (row.status === undefined || row.status === "completed") && offersRetry(row);
    if (((row.text && row.answerId) || again) && hasMessageMenuHost() && !env.readOnly)
      button("more", "action.more", t("message.moreMenu"));
  }
  const foot: MetalRow = { id: row.id, v: 0, k: "footer", ...(buttons.length > 0 && { buttons }) };
  return { parts: [foot], press: new Map([[row.id, (action) => runs.get(action)?.()]]) };
}
