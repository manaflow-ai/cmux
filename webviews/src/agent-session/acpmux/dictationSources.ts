// What the composer's mic dictates with (`agentPane.dictationSource`, composerSettings.ts): cmux's
// own dictation (the default), macOS Dictation, or a dictation app the person already uses, whose
// shortcut the host sends when the mic is pressed (`dictation.handoff`; Swift
// AgentPaneDictationHandoff). The page never names the keys: the host reads the source and its
// shortcut from the settings, so page script cannot type into another app. The mic's right-click
// lists cmux, macOS Dictation and each app this Mac has (`dictation.sources`), asked when the mic
// first shows and again each time its menu opens. Leo, 2026-11-07: "you can optionally have it be
// like, oh, you use Claude's thing, or ChatGPT's thing, or like it detects Claude's thing or
// ChatGPT's thing if you have that app open ... Or, like, maybe you can map the button to that thing,
// perhaps?" (design/composer-dictation.md).
import { useEffect, useSyncExternalStore } from "react";
import { callHost } from "./composer/attachmentSources";
import type { DictationSource } from "./composerSettings";
import type { StringKey, Translate } from "./i18n";

/// A dictation app this Mac has, as the host lists it.
export type InstalledDictationApp = { id: DictationSource; bundleId: string };

/// The apps' names: brand names, the same in every language. macOS Dictation's is a string.
const APP_NAMES: Partial<Record<DictationSource, string>> = {
  chatgpt: "ChatGPT",
  claude: "Claude",
  gemini: "Gemini",
  wisprFlow: "Wispr Flow",
  superwhisper: "Superwhisper",
};

/// The source's name for menus and labels.
export function dictationSourceName(source: DictationSource, t: Translate): string {
  if (source === "cmux") return "cmux";
  if (source === "macos") return t("dictation.source.macos");
  return APP_NAMES[source] ?? source;
}

/// Sources that are apps (their icon goes on the mic); cmux and macOS Dictation keep the mic.
export const isAppSource = (source: DictationSource) => source !== "cmux" && source !== "macos";

const EMPTY_APPS: readonly InstalledDictationApp[] = [];
const EMPTY_PARAMS = {};
let installed: readonly InstalledDictationApp[] = EMPTY_APPS;
let asking = false;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

const isSource = (value: unknown): value is DictationSource =>
  typeof value === "string" && Object.hasOwn(APP_NAMES, value);

/// Asks the host which dictation apps this Mac has (at most one ask at a time). An older host, or a
/// page with none, lists none: the menu then offers cmux and macOS Dictation only.
export function refreshDictationApps(): void {
  if (asking) return;
  asking = true;
  void callHost("dictation.sources", EMPTY_PARAMS)
    .then((answer) => {
      const list = (answer as { sources?: unknown } | null | undefined)?.sources;
      if (!Array.isArray(list) || list.length === 0) return EMPTY_APPS;
      const parsed: InstalledDictationApp[] = [];
      for (let i = 0; i < list.length; i += 1) {
        const app = list[i] as Partial<InstalledDictationApp> | null;
        if (app && isSource(app.id) && typeof app.bundleId === "string") {
          parsed.push({ id: app.id, bundleId: app.bundleId });
        }
      }
      return parsed.length === 0 ? EMPTY_APPS : parsed;
    })
    .catch(() => EMPTY_APPS)
    .then((next) => {
      asking = false;
      let same = next.length === installed.length;
      if (same) {
        for (let i = 0; i < next.length; i += 1) {
          const app = next[i]!;
          const was = installed[i];
          if (!was || was.id !== app.id || was.bundleId !== app.bundleId) {
            same = false;
            break;
          }
        }
      }
      if (same) return;
      installed = next;
      notifyListeners();
    });
}

/// Test and gallery seam: the apps as a host would list them.
export function setDictationApps(apps: readonly InstalledDictationApp[]): void {
  installed = apps;
  notifyListeners();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const read = () => installed;

/// The dictation apps this Mac has; the first use asks the host.
export function useDictationApps(): readonly InstalledDictationApp[] {
  useEffect(() => {
    if (!installed.length) refreshDictationApps();
  }, []);
  return useSyncExternalStore(subscribe, read, read);
}

/// The notice for a hand-off the host refused (its error code), naming the source.
export function handoffFailure(code: string | undefined, source: DictationSource, t: Translate): string {
  const name = dictationSourceName(source, t);
  const key: StringKey =
    code === "dictation.app_not_installed"
      ? "dictation.handoff.notInstalled"
      : code === "dictation.accessibility"
        ? "dictation.handoff.accessibility"
        : code === "dictation.bad_shortcut"
          ? "dictation.handoff.badShortcut"
          : "dictation.handoff.failed";
  return t(key, { name });
}
