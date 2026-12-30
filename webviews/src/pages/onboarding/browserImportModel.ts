import { intl } from "../../ui/intl";
// Shared browser-import types, helpers, and icon-probing hook used by both ImmersiveOnboarding
// (Stage 5) and the Command Palette standalone "Import from browser" window (ImportStep).
import { useEffect, useState } from "react";

export interface BrowserImportIcon {
  src: string;
  template: boolean;
}

export interface BrowserImportCounts {
  bookmarks: number;
  history: number;
  openTabs: number;
  extensions?: number;
  cookies: number;
  passwords: number;
  searchEngines: number;
}

export interface BrowserImportRowState {
  kind: "idle" | "waiting" | "importing" | "done" | "failed";
  dataKind?: string | null;
  counts?: BrowserImportCounts;
  reason?: string;
}

export interface BrowserImportRow {
  kind: "profile" | "awaiting";
  id?: string;
  browser?: string;
  browserName: string;
  profileName?: string | null;
  icon?: BrowserImportIcon | null;
  avatar?: BrowserImportIcon | null;
  needsFullDiskAccess?: boolean;
  checked?: boolean;
  state?: BrowserImportRowState;
  target?: string | null;
}

export interface BrowserImportState {
  phase:
    | "idle"
    | "detecting"
    | "ready"
    | "explainingAccess"
    | "confirmingPasswords"
    | "importing"
    | "finished"
    | "cancelled"
    | "failed";
  failure?: string | null;
  rows: readonly BrowserImportRow[];
  editable: boolean;
  targetChoices: readonly { id: string; name: string }[];
  targetFixed: boolean;
  kindChoices: readonly string[];
  kinds: readonly string[];
  keepsHistoryInSync: boolean;
  offersPasswordCSV: boolean;
  summary?: {
    counts: BrowserImportCounts;
    passwordsSkipped: number;
    passwordsConflicts: number;
    passwordsNotRead: boolean;
    someFailed: boolean;
  } | null;
  access?: {
    browserName: string;
    folder: string;
    requesting: boolean;
    notGranted: boolean;
  } | null;
  consent?: {
    keychainItems: readonly string[];
    includesFirefox: boolean;
    authorizing: boolean;
    denied: boolean;
  } | null;
}

export const IMPORT_KIND_LABELS: Record<string, string> = {
  bookmarks: "Bookmarks",
  history: "History",
  openTabs: "Open Tabs",
  extensions: "Extensions",
  cookies: "Sign-ins",
  searchEngines: "Search Engines",
  passwords: "Passwords",
};

export function formatImmersiveCounts(counts?: BrowserImportCounts | null): string {
  if (!counts) return "";
  const fmt = intl.NumberFormat();
  const parts: string[] = [];
  if (counts.bookmarks > 0) parts.push(`${fmt.format(counts.bookmarks)} bookmarks`);
  if (counts.history > 0) parts.push(`${fmt.format(counts.history)} history`);
  if (counts.openTabs > 0) parts.push(`${fmt.format(counts.openTabs)} tabs`);
  if ((counts.extensions ?? 0) > 0) parts.push(`${fmt.format(counts.extensions ?? 0)} extensions`);
  if (counts.cookies > 0) parts.push(`${fmt.format(counts.cookies)} sign-ins`);
  if (counts.passwords > 0) parts.push(`${fmt.format(counts.passwords)} passwords`);
  if (counts.searchEngines > 0) parts.push(`${fmt.format(counts.searchEngines)} search engines`);
  return parts.join(" · ");
}

/** Show one app icon per browser, in detection order, even with several profiles. */
export function browserHeaderIcons(rows: readonly BrowserImportRow[], darkTemplateSrcs: ReadonlySet<string>) {
  const seen = new Set<string>();
  const out: Array<{ name: string; src: string }> = [];
  for (let i = 0; i < rows.length; i += 1) {
    const { browserName, icon } = rows[i]!;
    if (!icon?.src || icon.template || darkTemplateSrcs.has(icon.src) || seen.has(browserName)) continue;
    seen.add(browserName);
    out.push({ name: browserName, src: icon.src });
    if (out.length === 4) break;
  }
  return out;
}

export interface FanSlot {
  x: number;
  y: number;
  rot: number;
  scale: number;
  z: number;
}

const FAN_SLOT_1: FanSlot = { x: 0, y: 0, rot: 0, scale: 1.08, z: 2 };
const FAN_SLOTS_2: readonly FanSlot[] = [
  { x: -17, y: 2, rot: -10, scale: 0.96, z: 1 },
  { x: 17, y: -1, rot: 8, scale: 1.02, z: 2 },
];
const FAN_SLOTS_3: readonly FanSlot[] = [
  { x: -29, y: 5, rot: -14, scale: 0.9, z: 1 },
  { x: 0, y: -3, rot: 0, scale: 1.04, z: 3 },
  { x: 29, y: 5, rot: 14, scale: 0.9, z: 2 },
];
const FAN_SLOTS_4: readonly FanSlot[] = [
  { x: -43, y: 7, rot: -16, scale: 0.88, z: 1 },
  { x: -15, y: -2, rot: -5.5, scale: 1.0, z: 3 },
  { x: 15, y: -2, rot: 5.5, scale: 1.0, z: 4 },
  { x: 43, y: 7, rot: 16, scale: 0.88, z: 2 },
];

export function fanSlot(index: number, count: number): FanSlot {
  if (count <= 1) return FAN_SLOT_1;
  if (count === 2) return index === 0 ? FAN_SLOTS_2[0]! : FAN_SLOTS_2[1]!;
  if (count === 3) return FAN_SLOTS_3[index]!;
  return FAN_SLOTS_4[index]!;
}

export const MAX_DARK_TEMPLATE_CACHE_ENTRIES = 256;
export const MAX_DARK_TEMPLATE_CACHE_CHARS = 256_000;
const darkTemplateCache = new Map<string, boolean>();
let darkTemplateCacheChars = 0;

function readDarkTemplateCache(url: string): boolean | undefined {
  const cached = darkTemplateCache.get(url);
  if (cached === undefined) return undefined;
  darkTemplateCache.delete(url);
  darkTemplateCache.set(url, cached);
  return cached;
}

export function writeDarkTemplateCache(url: string, isDark: boolean): void {
  if (darkTemplateCache.delete(url)) darkTemplateCacheChars -= url.length;
  if (url.length > MAX_DARK_TEMPLATE_CACHE_CHARS) return;
  while (
    darkTemplateCache.size >= MAX_DARK_TEMPLATE_CACHE_ENTRIES ||
    (darkTemplateCache.size > 0 && darkTemplateCacheChars + url.length > MAX_DARK_TEMPLATE_CACHE_CHARS)
  ) {
    const oldest = darkTemplateCache.keys().next().value;
    if (oldest === undefined) break;
    darkTemplateCache.delete(oldest);
    darkTemplateCacheChars -= oldest.length;
  }
  darkTemplateCache.set(url, isDark);
  darkTemplateCacheChars += url.length;
}

export function darkTemplateCacheStatsForTest(): { entries: number; chars: number; has: (url: string) => boolean } {
  return {
    entries: darkTemplateCache.size,
    chars: darkTemplateCacheChars,
    has: (url: string) => readDarkTemplateCache(url) !== undefined,
  };
}

export function resetDarkTemplateCacheForTest(): void {
  darkTemplateCache.clear();
  darkTemplateCacheChars = 0;
}

/** Detects single-color dark template icons so they can be rendered as theme-tinted CSS masks. */
export function useDarkTemplateIcons(rows: readonly BrowserImportRow[]): Set<string> {
  const [darkSrcs, setDarkSrcs] = useState<Set<string>>(() => {
    const init = new Set<string>();
    for (const [k, v] of darkTemplateCache) if (v) init.add(k);
    return init;
  });

  let srcKey = "";
  for (let i = 0; i < rows.length; i += 1) {
    const src = rows[i]!.icon?.src;
    if (src) srcKey = srcKey ? `${srcKey}\0${src}` : src;
  }

  useEffect(() => {
    if (typeof document === "undefined" || typeof Image === "undefined" || !srcKey) return;
    let cancelled = false;
    const pendingImages: HTMLImageElement[] = [];
    const seen = new Set<string>();
    let pos = 0;
    while (pos < srcKey.length) {
      const next = srcKey.indexOf("\0", pos);
      const url = next < 0 ? srcKey.slice(pos) : srcKey.slice(pos, next);
      pos = next < 0 ? srcKey.length : next + 1;
      if (!url || seen.has(url)) continue;
      seen.add(url);
      const cached = readDarkTemplateCache(url);
      if (cached !== undefined) {
        if (cached) {
          setDarkSrcs((prev) => {
            if (prev.has(url)) return prev;
            const next = new Set(prev);
            next.add(url);
            return next;
          });
        }
        continue;
      }
      const img = new Image();
      pendingImages.push(img);
      img.onload = () => {
        if (cancelled) return;
        try {
          const canvas = document.createElement("canvas");
          const w = Math.min(32, img.naturalWidth || 30);
          const h = Math.min(32, img.naturalHeight || 30);
          canvas.width = w;
          canvas.height = h;
          const ctx = canvas.getContext("2d");
          if (!ctx) return;
          ctx.drawImage(img, 0, 0, w, h);
          const data = ctx.getImageData(0, 0, w, h).data;
          let maxChan = 0;
          let opaqueCount = 0;
          for (let i = 0; i < data.length; i += 4) {
            if (data[i + 3]! > 24) {
              opaqueCount += 1;
              const m = Math.max(data[i]!, data[i + 1]!, data[i + 2]!);
              if (m > maxChan) maxChan = m;
            }
          }
          const isDark = opaqueCount > 0 && maxChan < 24;
          writeDarkTemplateCache(url, isDark);
          if (isDark) {
            setDarkSrcs((prev) => {
              if (prev.has(url)) return prev;
              const next = new Set(prev);
              next.add(url);
              return next;
            });
          }
        } catch {
          // Canvas image reading may be unavailable in test DOMs or tainted images.
        }
      };
      img.src = url;
    }
    return () => {
      cancelled = true;
      for (let i = 0; i < pendingImages.length; i += 1) pendingImages[i]!.onload = null;
    };
  }, [srcKey]);

  return darkSrcs;
}
