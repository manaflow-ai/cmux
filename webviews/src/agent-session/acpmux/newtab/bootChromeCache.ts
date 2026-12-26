// Lightweight non-sensitive UI chrome labels cached in localStorage so `nt-boot.js` can render
// the already-known placeholder, folder/machine labels, model/agent chip, permissions chip, and
// reasoning effort at t~0ms before deferred `pane.js` and `NewTabScreen` hydrate. Zero React
// imports (safe for `nt-boot.js` and `agent-pane-new-tab-lazy.test.ts`).
import type { BootCachedAccessChip, BootCachedEffortChip } from "./bootStartChips";

export const NEW_TAB_BOOT_CHROME_KEY = "cmux.acpmux.newTabBootChrome.v1";

export type NewTabBootChromeCache = {
  placeholder?: string;
  noFolder?: string;
  localMachine?: string;
  cloudMachine?: string;
  modelLabels?: Record<string, string>;
  harnessLabels?: Record<string, string>;
  accessChips?: Record<string, BootCachedAccessChip>;
  effortChips?: Record<string, BootCachedEffortChip>;
};

let lastSerialized: string | undefined;

export function readBootChromeCache(
  win: Window | null | undefined = typeof window !== "undefined" ? window : undefined,
): NewTabBootChromeCache {
  try {
    const raw = win?.localStorage?.getItem(NEW_TAB_BOOT_CHROME_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== "object") return {};
    return parsed as NewTabBootChromeCache;
  } catch {
    return {};
  }
}

export function writeBootChromeCache(
  next: NewTabBootChromeCache,
  win: Window | null | undefined = typeof window !== "undefined" ? window : undefined,
): void {
  try {
    const storage = win?.localStorage;
    if (!storage) return;
    const prev = readBootChromeCache(win);
    const merged: NewTabBootChromeCache = {
      ...(prev.placeholder ? { placeholder: prev.placeholder } : {}),
      ...(prev.noFolder ? { noFolder: prev.noFolder } : {}),
      ...(prev.localMachine ? { localMachine: prev.localMachine } : {}),
      ...(prev.cloudMachine ? { cloudMachine: prev.cloudMachine } : {}),
      ...(next.placeholder ? { placeholder: next.placeholder } : {}),
      ...(next.noFolder ? { noFolder: next.noFolder } : {}),
      ...(next.localMachine ? { localMachine: next.localMachine } : {}),
      ...(next.cloudMachine ? { cloudMachine: next.cloudMachine } : {}),
      ...(prev.modelLabels || next.modelLabels ? { modelLabels: { ...prev.modelLabels, ...next.modelLabels } } : {}),
      ...(prev.harnessLabels || next.harnessLabels
        ? { harnessLabels: { ...prev.harnessLabels, ...next.harnessLabels } }
        : {}),
      ...(prev.accessChips || next.accessChips ? { accessChips: { ...prev.accessChips, ...next.accessChips } } : {}),
      ...(prev.effortChips || next.effortChips ? { effortChips: { ...prev.effortChips, ...next.effortChips } } : {}),
    };
    const serialized = JSON.stringify(merged);
    if (serialized === lastSerialized) return;
    lastSerialized = serialized;
    storage.setItem(NEW_TAB_BOOT_CHROME_KEY, serialized);
  } catch {
    // Restricted storage is safe to ignore.
  }
}
