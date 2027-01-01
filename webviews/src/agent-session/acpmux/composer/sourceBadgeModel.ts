import { useCallback, useEffect, useSyncExternalStore } from "react";
import type { AttachmentSource } from "../attachments";
import { useT } from "../i18n";
import { callHost } from "./attachmentSources";

/// Caps on cached host-drawn app icons (data URLs) and negative retry timestamps in LRU order.
export const MAX_SOURCE_ICONS = 128;
export const MAX_FAILED_SOURCE_ICONS = 256;

/// Each app's icon once the host drew it: its data URL, bounded in LRU order with mounted badges pinned.
const icons = new Map<string, string>();
/// The apps asked now: at most one ask per app is in flight.
const asking = new Set<string>();
/// Mounted badges per bundle id so currently displayed icons are never evicted.
const drawn = new Map<string, number>();
/// When each app's last ask came back with no icon (refused, empty, not a PNG). The host may draw it
/// later (this Mac said a new attachment came from it), so the next badge of that app asks again,
/// but no sooner than ``ICON_RETRY_MS`` after.
const failed = new Map<string, number>();
const listeners = new Set<() => void>();
let iconEpoch = 0;
const RETURN_NULL = () => null;

/// How long after an ask that came back with no icon the next badge of that app may ask again.
export const ICON_RETRY_MS = 30_000;

function trimIcons(): void {
  if (icons.size <= MAX_SOURCE_ICONS) return;
  for (const key of icons.keys()) {
    if (icons.size <= MAX_SOURCE_ICONS) break;
    if (drawn.has(key) || asking.has(key)) continue;
    icons.delete(key);
  }
}

function rememberFailed(bundleId: string, at: number): void {
  failed.delete(bundleId);
  failed.set(bundleId, at);
  while (failed.size > MAX_FAILED_SOURCE_ICONS) {
    const oldest = failed.keys().next().value;
    if (oldest === undefined) break;
    failed.delete(oldest);
  }
}

function askIcon(bundleId: string): void {
  if (icons.has(bundleId) || asking.has(bundleId)) return;
  const at = failed.get(bundleId);
  if (at !== undefined && Date.now() - at < ICON_RETRY_MS) return;
  asking.add(bundleId);
  const epoch = iconEpoch;
  void callHost("attachment.sourceIcon", { bundleId })
    .then((answer) => {
      const src = (answer as { src?: unknown } | null | undefined)?.src;
      return typeof src === "string" && src.startsWith("data:image/png;base64,") ? src : null;
    })
    .catch(RETURN_NULL)
    .then((src) => {
      if (epoch !== iconEpoch) return;
      asking.delete(bundleId);
      if (!src) {
        rememberFailed(bundleId, Date.now());
        return;
      }
      failed.delete(bundleId);
      icons.delete(bundleId);
      icons.set(bundleId, src);
      trimIcons();
      if (listeners.size === 0) return;
      if (listeners.size === 1) {
        listeners.values().next().value!();
        return;
      }
      for (const listener of listeners) listener();
    });
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
};

/// The data URL of the icon of the app `bundleId` names, once the host drew it.
export function useSourceIcon(bundleId: string | undefined): string | undefined {
  const read = useCallback(() => (bundleId ? icons.get(bundleId) : undefined), [bundleId]);
  const src = useSyncExternalStore(subscribe, read, read);
  useEffect(() => {
    if (!bundleId) return;
    drawn.set(bundleId, (drawn.get(bundleId) ?? 0) + 1);
    const cached = icons.get(bundleId);
    if (cached !== undefined) {
      icons.delete(bundleId);
      icons.set(bundleId, cached);
    } else {
      askIcon(bundleId);
    }
    return () => {
      const count = (drawn.get(bundleId) ?? 1) - 1;
      if (count <= 0) drawn.delete(bundleId);
      else drawn.set(bundleId, count);
      trimIcons();
    };
  }, [bundleId]);
  return src;
}

/// "From Google Chrome", or "From Google Chrome · github.com" for a download; undefined for none.
export function useSourceLabel(source: AttachmentSource | undefined): string | undefined {
  const t = useT();
  if (!source) return undefined;
  return source.site
    ? t("attachment.sourceSite", { name: source.name, site: source.site })
    : t("attachment.source", { name: source.name });
}

/// A tile's tooltip with its source's line under its own.
export function withSourceLabel(title: string | undefined, label: string | undefined): string | undefined {
  if (!label) return title;
  return title ? `${title}\n${label}` : label;
}

/// Forgets the icons (the gallery's fixtures, a test).
export function resetSourceIcons(): void {
  iconEpoch += 1;
  icons.clear();
  asking.clear();
  drawn.clear();
  failed.clear();
}
