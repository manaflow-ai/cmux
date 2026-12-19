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
  const parts: string[] = [];
  if (counts.bookmarks > 0) parts.push(`${counts.bookmarks.toLocaleString()} bookmarks`);
  if (counts.history > 0) parts.push(`${counts.history.toLocaleString()} history`);
  if (counts.openTabs > 0) parts.push(`${counts.openTabs.toLocaleString()} tabs`);
  if ((counts.extensions ?? 0) > 0) parts.push(`${(counts.extensions ?? 0).toLocaleString()} extensions`);
  if (counts.cookies > 0) parts.push(`${counts.cookies.toLocaleString()} sign-ins`);
  if (counts.passwords > 0) parts.push(`${counts.passwords.toLocaleString()} passwords`);
  if (counts.searchEngines > 0) parts.push(`${counts.searchEngines.toLocaleString()} search engines`);
  return parts.join(" · ");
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

/** Show one app icon per browser, in detection order, even with several profiles. */
export function browserHeaderIcons(rows: readonly BrowserImportRow[], darkTemplateSrcs: ReadonlySet<string>) {
  const icons = new Map<string, string>();
  for (const { browserName, icon } of rows) {
    if (!icon?.src || icon.template || darkTemplateSrcs.has(icon.src) || icons.has(browserName)) continue;
    icons.set(browserName, icon.src);
    if (icons.size === 4) break;
  }
  return Array.from(icons, ([name, src]) => ({ name, src }));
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
