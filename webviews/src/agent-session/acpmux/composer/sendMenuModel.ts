// The send slot's menu (SendMenu.tsx): the ways one draft can go, and the key that sends it each
// way from the prompt. The keys are the Return forms the app leaves to a focused composer
// (KeyBindingDefaults.textInputKeys, exported as the action catalog's `text_input_keys`: "Return
// sends and its Command, Shift and Option forms steer, add a line or send another way"), so no
// app binding takes them from the prompt. Shift-Return and Option-Return add a line.
// Sending in a side chat is a menu action, with no Return shortcut.
// The menu draws its keys from this table and the composer's key handler reads the same table,
// so a key drawn on a row is the key that runs it.

import { CMUX_COMMANDS } from "../cmuxCommands";
import type { FollowUpMode } from "../followUpMode";
import type { StringKey } from "../i18n";
import { FORK_ICON } from "../icons/forkIcon";

export type SendChoice = "send" | "queue" | "steer" | "side";

/** `/side`, which Send in side chat runs with the draft as its prompt (cmuxCommands.ts). By name:
 * `/fork` shares its action (cmux#65863). */
export const SIDE_COMMAND = CMUX_COMMANDS.find((command) => command.name === "side");

export type SendKey = {
  /** Command held (⌘). */
  meta: boolean;
  /** Option held (⌥). */
  alt: boolean;
  /** The key as the menu draws it, one glyph per key: ["⌘", "↩"]. */
  glyphs: readonly string[];
  /** The key in `aria-keyshortcuts` form. */
  aria: string;
};

export const SEND_KEYS: Record<SendChoice, SendKey | undefined> = {
  send: { meta: false, alt: false, glyphs: ["↩"], aria: "Enter" },
  queue: { meta: true, alt: false, glyphs: ["⌘", "↩"], aria: "Meta+Enter" },
  steer: { meta: true, alt: false, glyphs: ["⌘", "↩"], aria: "Meta+Enter" },
  side: undefined,
};

/** The row's name, in the pane's strings. */
export const SEND_LABELS: Record<SendChoice, StringKey> = {
  send: "composer.send",
  queue: "composer.sendMenuQueue",
  steer: "composer.sendMenuSteer",
  side: "composer.sendMenuSide",
};

/** The row's icon (the icon look only; icons/cmuxIcons.json). */
export const SEND_ICONS: Record<SendChoice, string> = {
  send: "composer.send",
  queue: "time.waiting",
  steer: "composer.steer",
  side: FORK_ICON,
};

/** The way a Return key press sends, or undefined for any other key (Shift/Option-Return add a line). */
export function sendChoiceForKey(
  event: {
    key: string;
    metaKey: boolean;
    altKey: boolean;
    shiftKey: boolean;
    ctrlKey: boolean;
  },
  followUpMode: FollowUpMode = "steer",
): SendChoice | undefined {
  if (event.key !== "Enter" || event.shiftKey || event.ctrlKey) return undefined;
  const order: readonly SendChoice[] =
    followUpMode === "queue" ? ["send", "steer", "queue", "side"] : ["send", "queue", "steer", "side"];
  return order.find((choice) => {
    const key = SEND_KEYS[choice];
    return key !== undefined && key.meta === event.metaKey && key.alt === event.altKey;
  });
}

/**
 * The rows the menu shows, in order. A way that would do what Send does, or that this chat cannot
 * do now, has no row (never a disabled one):
 * - `queue` only while a turn runs and Send takes the prompt into it (`sendSteers`): otherwise Send
 *   already queues behind the turn, or there is no turn to wait for.
 * - `steer` only while a turn runs, Send queues behind it, and ⌘Return steers (`sendQueues`):
 *   otherwise Send already steers or the agent cannot steer.
 * - `side` only where `/side <prompt>` forks this chat (`side`): the side chat's prompt takes the
 *   draft's files too (#40066).
 * A menu with Send alone is no menu: the slot keeps its ordinary right-click.
 */
export function sendMenuChoices(state: {
  draft: boolean;
  sendSteers: boolean;
  sendQueues?: boolean;
  side: boolean;
}): SendChoice[] {
  if (!state.draft) return [];
  const choices: SendChoice[] = ["send"];
  if (state.sendSteers) choices.push("queue");
  else if (state.sendQueues) choices.push("steer");
  if (state.side) choices.push("side");
  return choices.length > 1 ? choices : [];
}
