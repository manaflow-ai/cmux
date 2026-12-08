// Shared browser-import types, helpers, and icon-probing hook used by both ImmersiveOnboarding
// (Stage 5) and the Command Palette standalone "Import from browser" window (ImportStep).
import { useEffect, useState } from "react";
import type { Strings } from "../shared/i18n";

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

/** Each data kind's name: the onboarding table's keys (`onboarding.kind.*`, shared with the tool window). */
export const IMPORT_KIND_LABEL_KEYS: Record<string, string> = {
  bookmarks: "onboarding.kind.bookmarks",
  history: "onboarding.kind.history",
  openTabs: "onboarding.kind.openTabs",
  extensions: "onboarding.kind.extensions",
  cookies: "onboarding.kind.signIns",
  searchEngines: "onboarding.immersive.kind.searchEngines",
  passwords: "onboarding.kind.passwords",
};

/** A data kind's name in the page's language; an unknown kind reads as its id. */
export function importKindLabel(s: Strings, kind: string): string {
  const key = IMPORT_KIND_LABEL_KEYS[kind];
  return key ? s.t(key) : kind;
}

/** Each count's plural string ("%lld bookmarks"), in the order the summary lists them. */
const IMPORT_COUNT_KEYS: ReadonlyArray<[keyof BrowserImportCounts, string]> = [
  ["bookmarks", "onboarding.immersive.count.bookmarks"],
  ["history", "onboarding.immersive.count.history"],
  ["openTabs", "onboarding.immersive.count.tabs"],
  ["extensions", "onboarding.immersive.count.extensions"],
  ["cookies", "onboarding.immersive.count.signIns"],
  ["passwords", "onboarding.immersive.count.passwords"],
  ["searchEngines", "onboarding.immersive.count.searchEngines"],
];

/** "1,204 bookmarks · 3 tabs", each count in the language's plural form. */
export function formatImmersiveCounts(s: Strings, counts?: BrowserImportCounts | null): string {
  if (!counts) return "";
  return IMPORT_COUNT_KEYS.filter(([kind]) => (counts[kind] ?? 0) > 0)
    .map(([kind, key]) => s.format(key, String(counts[kind] ?? 0)))
    .join(" · ");
}

const NON_BROWSER_IMPORT_IDS = new Set(["chatgpt", "claude", "chatgptclassic"]);
const NON_BROWSER_IMPORT_NAMES = new Set([
  "chatgpt",
  "chatgpt classic",
  "claude",
  "capy",
  "cursor",
  "discord",
  "slack",
  "visual studio code",
  "vs code",
  "code",
  "notion",
  "linear",
  "figma",
  "spotify",
  "obsidian",
  "windsurf",
  "codex",
  "electron",
]);

export function isActualWebBrowserRow(row: BrowserImportRow): boolean {
  const id = (row.browser ?? row.id ?? "").toLowerCase();
  if (id.startsWith("found.") || NON_BROWSER_IMPORT_IDS.has(id)) return false;
  const name = row.browserName.trim().toLowerCase();
  if (NON_BROWSER_IMPORT_NAMES.has(name)) return false;
  return true;
}

export interface FanSlot {
  x: number;
  y: number;
  rot: number;
  scale: number;
  z: number;
}

export function fanSlot(index: number, count: number): FanSlot {
  if (count <= 1) return { x: 0, y: 0, rot: 0, scale: 1.08, z: 2 };
  if (count === 2) {
    return index === 0 ? { x: -17, y: 2, rot: -10, scale: 0.96, z: 1 } : { x: 17, y: -1, rot: 8, scale: 1.02, z: 2 };
  }
  if (count === 3) {
    return [
      { x: -29, y: 5, rot: -14, scale: 0.9, z: 1 },
      { x: 0, y: -3, rot: 0, scale: 1.04, z: 3 },
      { x: 29, y: 5, rot: 14, scale: 0.9, z: 2 },
    ][index]!;
  }
  return [
    { x: -43, y: 7, rot: -16, scale: 0.88, z: 1 },
    { x: -15, y: -2, rot: -5.5, scale: 1.0, z: 3 },
    { x: 15, y: -2, rot: 5.5, scale: 1.0, z: 4 },
    { x: 43, y: 7, rot: 16, scale: 0.88, z: 2 },
  ][index]!;
}

const darkTemplateCache = new Map<string, boolean>();

/** Detects single-color dark template icons so they can be rendered as theme-tinted CSS masks. */
export function useDarkTemplateIcons(rows: readonly BrowserImportRow[]): Set<string> {
  const [darkSrcs, setDarkSrcs] = useState<Set<string>>(() => {
    const init = new Set<string>();
    for (const [k, v] of darkTemplateCache) if (v) init.add(k);
    return init;
  });

  const srcKey = rows
    .map((r) => r.icon?.src ?? "")
    .filter(Boolean)
    .join("\0");

  useEffect(() => {
    if (typeof document === "undefined" || typeof Image === "undefined" || !srcKey) return;
    let cancelled = false;
    const urls = Array.from(new Set(srcKey.split("\0").filter(Boolean)));
    for (const url of urls) {
      if (darkTemplateCache.has(url)) continue;
      const img = new Image();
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
          darkTemplateCache.set(url, isDark);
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
    };
  }, [srcKey]);

  return darkSrcs;
}
