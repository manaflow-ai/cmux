import { useSyncExternalStore } from "react";

/// The chat's structure a look reshapes, beyond its paint (examples/looks/README.md "Chat layout"):
/// the `agentPane.display.layout.*` rows (schemas/settings/source/agent-pane-display.json). The
/// host's `display` event carries them with the rest of the chat's look (setChatDisplay), so a
/// changed setting reshapes the open chat at once, with no reload. Each value lands on the page
/// root as a data attribute (`<html data-chat-composer="pill">`) and chatLayout.css draws it; the
/// default of each leaves no attribute, so a page with none of these set renders as before. Your
/// messages are always bubbles: Message Layout (`agentPane.display.layout.messages`: bubbles, flat
/// rows, cards) is removed (Leo, 2026-12-08: "i dont think we want those options"), and a stored
/// value is a retired key (schemas/settings/retired-keys.json) this map never reads.
///
/// Every arm is height-neutral for the transcript's row model (model.ts): a message keeps its
/// padding, line height and column share, only its side, fill and outline change, so the
/// virtual list's measured heights stay right when a look switches under an open chat.
export const CHAT_LAYOUT = {
  composer: { key: "agentPane.display.layout.composer", attr: "chatComposer", arms: ["rounded", "pill", "square"] },
  header: { key: "agentPane.display.layout.header", attr: "chatHeader", arms: ["full", "quiet"] },
} as const;

type Slots = typeof CHAT_LAYOUT;
export type ChatLayout = { [K in keyof Slots]: Slots[K]["arms"][number] };

export const DEFAULT_CHAT_LAYOUT: ChatLayout = {
  composer: "rounded",
  header: "full",
};

/// The layout a `display` map asks for; an unknown or missing value is that slot's default.
export function resolveChatLayout(raw: unknown): ChatLayout {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return DEFAULT_CHAT_LAYOUT;
  const values = raw as Record<string, unknown>;
  const composerRaw = values[CHAT_LAYOUT.composer.key];
  const headerRaw = values[CHAT_LAYOUT.header.key];
  const composer: ChatLayout["composer"] =
    composerRaw === "rounded" || composerRaw === "pill" || composerRaw === "square"
      ? composerRaw
      : DEFAULT_CHAT_LAYOUT.composer;
  const header: ChatLayout["header"] =
    headerRaw === "full" || headerRaw === "quiet" ? headerRaw : DEFAULT_CHAT_LAYOUT.header;
  if (composer === DEFAULT_CHAT_LAYOUT.composer && header === DEFAULT_CHAT_LAYOUT.header) {
    return DEFAULT_CHAT_LAYOUT;
  }
  return { composer, header };
}

/// Writes `layout` onto `root` as data attributes; a slot at its default removes its attribute.
export function applyChatLayout(root: HTMLElement, layout: ChatLayout): void {
  const composerAttr = CHAT_LAYOUT.composer.attr;
  if (layout.composer === DEFAULT_CHAT_LAYOUT.composer) {
    if (root.dataset[composerAttr] !== undefined) delete root.dataset[composerAttr];
  } else if (root.dataset[composerAttr] !== layout.composer) {
    root.dataset[composerAttr] = layout.composer;
  }
  const headerAttr = CHAT_LAYOUT.header.attr;
  if (layout.header === DEFAULT_CHAT_LAYOUT.header) {
    if (root.dataset[headerAttr] !== undefined) delete root.dataset[headerAttr];
  } else if (root.dataset[headerAttr] !== layout.header) {
    root.dataset[headerAttr] = layout.header;
  }
}

let current: ChatLayout = DEFAULT_CHAT_LAYOUT;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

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

/// The `display` event's map (chatDisplay.ts setChatDisplay): the page follows at once.
export function configureChatLayout(raw: unknown): void {
  const next = resolveChatLayout(raw);
  if (typeof document !== "undefined") applyChatLayout(document.documentElement, next);
  if (next.composer === current.composer && next.header === current.header) return;
  current = next;
  notifyListeners();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const snapshot = () => current;

export const useChatLayout = (): ChatLayout => useSyncExternalStore(subscribe, snapshot, snapshot);
