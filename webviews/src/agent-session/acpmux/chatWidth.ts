import { useSyncExternalStore } from "react";
import { onInterfaceScaleChange } from "../../ui/interfaceScale";
import { chatDisplay, type ChatDisplay } from "./chatDisplay";

/// The chat's one column: Settings > Agents > Chat Layout > Chat Text Width (`agentPane.display.width`,
/// 800 by default) or Chat Full Width (`agentPane.display.fullWidth`), read by chatDisplay.ts. Every
/// chat in every pane draws that width, capped only by the pane
/// (https://github.com/manaflow-ai/cmux/issues/36299). Before, the default 800 left the column to a
/// Debug trial (`agent.chatWidth`): 62.5% of the pane between 720 and 800px, so chats in panes of
/// different widths drew different columns and only a non-default width followed the setting.
///
/// The column is CSS (`--cv-column` in conversation/conversation.css, set by chatDisplay.ts);
/// model.ts transcriptColumn mirrors it here.
export interface ChatColumn {
  /// The column's narrowest width and its cap, in px; between them it takes the pane's width.
  readonly min: number;
  readonly max: number;
}

/// A pane changed its overlay shift without resizing the transcript. Scoped to its shell.
export const CHAT_LAYOUT_EVENT = "cmux-chat-layout";

const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const FULL_WIDTH_COLUMN: ChatColumn = { min: 0, max: Infinity };
export type ChatSizing = { scale: number };
type Snapshot = ChatSizing;

function notifyListeners(): void {
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// `--cmux-ui-scale` from `<html>`'s inline style, never computed: only inline writes of it exist (the
/// host's zoom scripts, PageChromiumDocumentScripts.swift and DesignSettings.swift, the gallery and the
/// tests), and no rule declares it, so with none inline the computed value was empty too. A computed
/// read restyles whatever is dirty first, and at a chat page's start that is every element of its
/// drawn copy (chatSnapshot/paint.ts) too.
const readUIScale = (): number => {
  if (typeof document === "undefined") return 1;
  const value = Number.parseFloat(document.documentElement?.style?.getPropertyValue?.("--cmux-ui-scale") ?? "");
  return Number.isFinite(value) && value > 0 ? value : 1;
};

let currentScale = readUIScale();
let currentSnapshot: Snapshot = { scale: currentScale };

/// The page publishes its effective page zoom when Interface Scale or Agent Chat Zoom changes.
/// CSS responds to the token directly; this store notification also makes row measurement and
/// gutter decisions use the same scale on the next render.
const refreshUIScale = (): void => {
  const next = readUIScale();
  if (next === currentScale) return;
  currentScale = next;
  currentSnapshot = { scale: currentScale };
  notifyListeners();
};

let watched: Window | undefined;
let stopWatchedScale: (() => void) | undefined;
/// Listens for the page's scale changes on its window. A page keeps one window for its life; a test
/// that installs its DOM after this module loaded has a new one, so the next subscriber moves the
/// listener there and reads that window's scale.
const watchUIScale = (): void => {
  if (typeof window === "undefined" || watched === window) return;
  stopWatchedScale?.();
  watched = window;
  stopWatchedScale = onInterfaceScaleChange(refreshUIScale, window);
  refreshUIScale();
};
watchUIScale();

/// The column the user's Text Width or Full Width sets (`agentPane.display.*`, chatDisplay.ts),
/// mirroring its `--cv-column`: the pane's whole width up to the cap, at least 720px or the cap.
export const displayColumn = (display: ChatDisplay, scale: number = currentScale): ChatColumn =>
  display.fullWidth ? FULL_WIDTH_COLUMN : { min: Math.min(720, display.width) / scale, max: display.width / scale };
/// The column `display` sets, at the page zoom `scale`.
export const chatColumnOf = (display: ChatDisplay = chatDisplay(), scale: number = currentScale): ChatColumn =>
  displayColumn(display, scale);
/// The column now.
export const chatColumn = (): ChatColumn => chatColumnOf();

const subscribe = (listener: () => void) => {
  watchUIScale();
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const snapshot = () => currentSnapshot;

/// The effective page zoom the column is sized at, as a subscribed snapshot. Pass
/// `scale` on explicitly: a zero-argument read can be memoized across renders by React Compiler.
export const useChatSizing = (): ChatSizing => useSyncExternalStore(subscribe, snapshot, snapshot);

/// The effective page zoom currently used by chat sizing, for callers that need the same snapshot
/// while deriving a secondary layout measurement.
export const uiScale = (): number => currentScale;
