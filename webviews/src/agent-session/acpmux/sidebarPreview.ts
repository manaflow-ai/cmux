/** Opt-in visual treatments for a session's latest-reply hover card. */
export type SidebarPreviewVariant = "card" | "quiet" | "outline";

const DEFAULT_VARIANT: SidebarPreviewVariant = "card";
const isVariant = (value: unknown): value is SidebarPreviewVariant =>
  value === "card" || value === "quiet" || value === "outline";

/** Reads a Debug layout value or the prototype's `?sidebarPreview=` query. */
export function readSidebarPreviewVariant(value: unknown): SidebarPreviewVariant {
  return isVariant(value) ? value : DEFAULT_VARIANT;
}

const queryVariant = (): SidebarPreviewVariant | undefined => {
  // A closed window (a torn-down page, or a test's jsdom after close) keeps `window` but drops its
  // location; this runs once at module load, so it must not throw there.
  if (typeof window === "undefined" || !window.location) return undefined;
  const query = new URLSearchParams(window.location.search).get("sidebarPreview");
  return isVariant(query) ? query : undefined;
};

const queryOverride = queryVariant();
let nativeVariant =
  typeof document === "undefined"
    ? DEFAULT_VARIANT
    : readSidebarPreviewVariant(document.documentElement.dataset.acpmuxSidebarPreview);
let customizationOverride: SidebarPreviewVariant | undefined;
let current = queryOverride ?? nativeVariant;
const listeners = new Set<() => void>();

const publish = (next: SidebarPreviewVariant): void => {
  if (next === current) return;
  current = next;
  if (typeof document !== "undefined") {
    if (next === DEFAULT_VARIANT) delete document.documentElement.dataset.acpmuxSidebarPreview;
    else document.documentElement.dataset.acpmuxSidebarPreview = next;
  }
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  for (const listener of listeners) listener();
};

/** Applies `layout.sidebarPreviewVariant` from the host's customization bridge. Passing no value
 * removes the customization override and restores the native Debug Settings baseline. */
export function configureSidebarPreviewVariant(value: unknown): void {
  customizationOverride = value === undefined ? undefined : readSidebarPreviewVariant(value);
  publish(queryOverride ?? customizationOverride ?? nativeVariant);
}

/** Applies the native Debug Settings baseline without clearing a user's explicit layout override. */
export function configureNativeSidebarPreviewVariant(value: unknown): void {
  nativeVariant = readSidebarPreviewVariant(value);
  if (customizationOverride === undefined) publish(queryOverride ?? nativeVariant);
}
