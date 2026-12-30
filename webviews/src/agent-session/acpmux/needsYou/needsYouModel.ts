import type { Translate } from "../i18n";
import { messagePreview } from "../conversation/incomingMessage";
import { promptPreview } from "../conversation/nextStepAsk";
import type { QuestionReply } from "../question/model";
import type { AskContext } from "./context";
import type { NeedsYouAnswer, NeedsYouItem } from "./model";

/// The Debug choice `agentPane.debug.needsYou` (data-needs-you on <html>): `pinned` (the default)
/// draws each ask with its answers; `compact` one line per ask; `off` no badge at all. The host
/// also writes `off` while the App Store's Needs You item is not installed
/// (`agentPane.needsYou.enabled`, off by default): no badge, no list, and no link opens one.
export type NeedsYouMode = "pinned" | "compact" | "off";

const MODE_CAPABILITIES = {
  pinned: { answers: true, askAbout: true, goToSource: true, detail: true },
  compact: { answers: false, askAbout: false, goToSource: true, detail: false },
  off: { answers: false, askAbout: false, goToSource: false, detail: false },
} as const;

/// Shared visibility policy for native menu descriptors.
export function needsYouModeCapabilities(mode: NeedsYouMode): {
  readonly answers: boolean;
  readonly askAbout: boolean;
  readonly goToSource: boolean;
  readonly detail: boolean;
} {
  return MODE_CAPABILITIES[mode];
}

export function needsYouMode(
  root: { dataset: DOMStringMap } | undefined = globalThis.document?.documentElement,
): NeedsYouMode {
  const value = root?.dataset.needsYou;
  return value === "off" || value === "compact" ? value : "pinned";
}

/// Where the expanded row opens another chat: `right` (the default), `workspace` (jump to the tab
/// that shows the chat, in whatever workspace or window), `newWorkspace`.
export type NeedsYouPlace = "right" | "workspace" | "newWorkspace";

export type NeedsYouActions = {
  /// Sends a one-click answer; rejects when acpmux refused it.
  answer(item: NeedsYouItem, answer: NeedsYouAnswer): Promise<unknown>;
  /// Opens the chat the ask is in, at the ask.
  goTo(item: NeedsYouItem): void;
  /// Opens a side session about the asking chat (`_acpmux/btw`) beside it, its first prompt the
  /// question seeded with the ask; rejects when it could not.
  ask(item: NeedsYouItem, question: string): Promise<unknown>;
  /// Sends an expanded question's whole answer (every item, an Other text); rejects when it was
  /// refused or could not be sent from here (another chat's question opens that chat instead).
  reply?(item: NeedsYouItem, sent: QuestionReply): Promise<unknown>;
  /// The turns before the ask, for the context stage (context.ts).
  context?(item: NeedsYouItem): AskContext;
  /// Opens another chat's ask at `place`: on the right (the default, as Go to source), the
  /// workspace whose tab shows it, or a new workspace (`chat.asks.open {where}`).
  open?(item: NeedsYouItem, place: NeedsYouPlace): void;
  /// Whether `open` can open the ask's chat: another chat on this pane's own acpmux, never the chat
  /// on screen (its ask is already here) or another computer's.
  opensElsewhere?(item: NeedsYouItem): boolean;
};

/// The ask's line, shared by the web list and native descriptors: its own text, else what its
/// kind says (a permission asks to allow, anything else for an answer).
export function askText(item: NeedsYouItem, t: Translate): string {
  // A guest's held prompt reads as its text, as a question reads as its prompt; an answer to an ask
  // as the answer, not its quote of the ask (conversation/nextStepAsk.ts).
  if (item.kind === "held" && item.promptId) return messagePreview(promptPreview(item.ask));
  if (item.kind === "held") return t("needsYou.held", { n: item.held ?? 1, peer: item.ask });
  return item.ask || t(item.kind === "approval" ? "needsYou.waitingPermission" : "needsYou.waiting");
}

/// The side session's first prompt (`_acpmux/btw`): the ask, then the person's question, so the
/// side session answers about this ask from the chat's conversation without the chat re-reading.
export function sideQuestionPrompt(item: NeedsYouItem, question: string): string {
  // l10n-allow: a prompt to the agent, never shown to the person
  const lines = [
    "I am about to answer an open ask from this chat and want to understand it first.",
    `The ask (${item.kind}): ${item.ask || "waiting for my answer"}`,
  ];
  if (item.detail) lines.push(`Details: ${item.detail}`);
  const opts = item.question?.items[0]?.options;
  if (opts && opts.length > 0) {
    const labels: string[] = [];
    for (let i = 0; i < opts.length; i += 1) labels.push(opts[i]!.label);
    lines.push(`Choices: ${labels.join(" / ")}`);
  }
  lines.push(
    `My question: ${question}`,
    "Answer briefly from what this chat has done: what the agent is doing, why it asks, and what each answer would lead to.",
  );
  return lines.join("\n");
}

/// A permission's answer's letter in the needs-you list: y allows once, n denies (the permission
/// card itself takes no letters since Unified C2). A question's choices and a held pair's Resume
/// have none; the list offers no lasting allow, so it has no a.
export function answerKey(item: NeedsYouItem, choice: NeedsYouAnswer): "y" | "n" | undefined {
  if (!item.permissionId || item.question || item.kind === "held") return undefined;
  return choice.tone === "allow" ? "y" : choice.tone === "deny" ? "n" : undefined;
}

/// Where the keyboard belongs to a field or a picker in the list (Ask about this, a question's form).
const TYPES_HERE =
  'input, textarea, select, [contenteditable]:not([contenteditable="false"]), [role="textbox"], [role="menu"], [role="listbox"], [role="combobox"]';

type KeyedEvent = Pick<KeyboardEvent, "key" | "metaKey" | "ctrlKey" | "altKey" | "shiftKey" | "target"> & {
  repeat?: boolean;
  isComposing?: boolean;
  keyCode?: number;
  defaultPrevented?: boolean;
};

/// The answer letter a key press is in the list, and the row it was pressed in (the row element with
/// focus, if any); none while a field has the keyboard.
export function keyedLetter(event: KeyedEvent): { key: "y" | "n"; row: Element | null } | null {
  if (event.defaultPrevented || event.repeat || event.isComposing || event.keyCode === 229) return null;
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return null;
  const key = event.key.toLowerCase();
  if (key !== "y" && key !== "n") return null;
  const target = event.target as Element | null;
  const element = typeof target?.closest === "function" ? target : null;
  if (element?.closest(TYPES_HERE)) return null;
  return { key, row: element?.closest(".acpmux-needs-you-item") ?? null };
}

/// A row's enabled answer button for `key`.
export const answerButton = (row: Element, key: "y" | "n") =>
  row.querySelector<HTMLButtonElement>(`button[data-answer-key="${key}"]:not(:disabled)`);

/// The answer button a key presses in the list: y or n answers the row that has focus, or the top
/// row with a lettered answer when the list itself has it. None while a field has the keyboard.
export function keyedAnswer(event: KeyedEvent, panel: Element): HTMLButtonElement | null {
  const pressed = keyedLetter(event);
  if (!pressed) return null;
  let row = pressed.row;
  if (!row) {
    const items = panel.querySelectorAll(".acpmux-needs-you-item");
    for (let i = 0; i < items.length; i += 1) {
      const each = items[i]!;
      if (each.querySelector("[data-answer-key]")) {
        row = each;
        break;
      }
    }
  }
  return row ? answerButton(row, pressed.key) : null;
}

/// Whether an ask has a y or n answer.
export function lettered(item: NeedsYouItem): boolean {
  if (!item.permissionId || item.question || item.kind === "held") return false;
  for (let i = 0; i < item.answers.length; i += 1) {
    const tone = item.answers[i]!.tone;
    if (tone === "allow" || tone === "deny") return true;
  }
  return false;
}
