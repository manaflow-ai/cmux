// Lightweight non-sensitive UI chrome labels cached in localStorage so `nt-boot.js` can render
// the already-known placeholder, folder/machine labels, and model/agent chip at t~0ms before
// deferred `pane.js` and `NewTabScreen` hydrate. Zero React imports (safe for `nt-boot.js` and
// `agent-pane-new-tab-lazy.test.ts`).

export const NEW_TAB_BOOT_CHROME_KEY = "cmux.acpmux.newTabBootChrome.v1";

export type NewTabBootChromeCache = {
  placeholder?: string;
  noFolder?: string;
  localMachine?: string;
  cloudMachine?: string;
  modelLabels?: Record<string, string>;
  harnessLabels?: Record<string, string>;
  showDictation?: boolean;
};

const bootChromeCacheByStorage = new WeakMap<Storage, { raw: string | null; value: NewTabBootChromeCache }>();

function cloneBootChrome(value: NewTabBootChromeCache): NewTabBootChromeCache {
  const out: NewTabBootChromeCache = { ...value };
  if (value.modelLabels) out.modelLabels = { ...value.modelLabels };
  if (value.harnessLabels) out.harnessLabels = { ...value.harnessLabels };
  return out;
}

function parseBootChromeRaw(storage: Storage, raw: string | null): NewTabBootChromeCache {
  const cached = bootChromeCacheByStorage.get(storage);
  if (cached && cached.raw === raw) return cached.value;
  let value: NewTabBootChromeCache = {};
  if (raw) {
    try {
      const parsed = JSON.parse(raw) as unknown;
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        value = parsed as NewTabBootChromeCache;
      }
    } catch {
      value = {};
    }
  }
  bootChromeCacheByStorage.set(storage, { raw, value });
  return value;
}

export function readBootChromeCache(
  win: Window | null | undefined = typeof window !== "undefined" ? window : undefined,
): NewTabBootChromeCache {
  try {
    const storage = win?.localStorage;
    if (!storage) return {};
    const raw = storage.getItem(NEW_TAB_BOOT_CHROME_KEY);
    if (!raw) return {};
    return cloneBootChrome(parseBootChromeRaw(storage, raw));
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
    const prevRaw = storage.getItem(NEW_TAB_BOOT_CHROME_KEY);
    const prev = parseBootChromeRaw(storage, prevRaw);
    const merged: NewTabBootChromeCache = {};
    const placeholder = next.placeholder || prev.placeholder;
    if (placeholder) merged.placeholder = placeholder;
    const noFolder = next.noFolder || prev.noFolder;
    if (noFolder) merged.noFolder = noFolder;
    const localMachine = next.localMachine || prev.localMachine;
    if (localMachine) merged.localMachine = localMachine;
    const cloudMachine = next.cloudMachine || prev.cloudMachine;
    if (cloudMachine) merged.cloudMachine = cloudMachine;
    const mergeDefined = (a?: Record<string, string>, b?: Record<string, string>): Record<string, string> => {
      const out: Record<string, string> = {};
      if (a) {
        for (const k in a) {
          if (Object.prototype.hasOwnProperty.call(a, k) && a[k] !== undefined) out[k] = a[k];
        }
      }
      if (b) {
        for (const k in b) {
          if (Object.prototype.hasOwnProperty.call(b, k)) {
            if (b[k] !== undefined) out[k] = b[k];
            else delete out[k];
          }
        }
      }
      return out;
    };
    if (prev.modelLabels || next.modelLabels) merged.modelLabels = mergeDefined(prev.modelLabels, next.modelLabels);
    if (prev.harnessLabels || next.harnessLabels) {
      merged.harnessLabels = mergeDefined(prev.harnessLabels, next.harnessLabels);
    }
    if (typeof next.showDictation === "boolean") merged.showDictation = next.showDictation;
    else if (typeof prev.showDictation === "boolean") merged.showDictation = prev.showDictation;
    const serialized = JSON.stringify(merged);
    if (prevRaw === serialized) return;
    storage.setItem(NEW_TAB_BOOT_CHROME_KEY, serialized);
    bootChromeCacheByStorage.set(storage, { raw: serialized, value: merged });
  } catch {
    // Restricted storage is safe to ignore.
  }
}
