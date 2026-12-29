import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
import { lazyChunk } from "../../../lazyChunk";
import bundled from "./cmuxIcons.json";
import type { IconAccent, IconLayer, IconPack, IconStyle } from "./types";

/// `pack` with `overlay`'s drawings in place of its own (Debug Settings `icons.family`).
export function overlaidIconPack(pack: IconPack, overlay: IconPack): IconPack {
  return { ...pack, icons: { ...pack.icons, ...overlay.icons } };
}

/// The pack built into the pane.
export const bundledIconPack = bundled as IconPack;

/// The family the host set on the page (`data-icon-family`, AgentPaneTunables.documentAttributes); none is
/// the pack. A pooled page learns it when it is claimed, after its first render, so readers subscribe.
export function documentIconFamily(): string | undefined {
  return typeof document === "undefined" ? undefined : document.documentElement.dataset.iconFamily;
}

const familyListeners = new Set<() => void>();
let stopFamilyObserver: (() => void) | null = null;
let loadedCustom: IconPack | undefined;
let customLoad: Promise<IconPack> | undefined;

function notifyFamilyListeners(): void {
  for (const notify of familyListeners) notify();
}

/// The cmux custom icon pack once its lazy chunk has loaded, or undefined before first use.
export function loadedCustomIconPack(): IconPack | undefined {
  return loadedCustom;
}

/// Loads the cmux custom icon overlay (`cmuxIconsCustom.json`) on demand when `data-icon-family="custom"`
/// is active, then notifies icon-family subscribers so components and CSS masks refresh.
export const loadCustomIconPack = lazyChunk((): Promise<IconPack> => {
  if (loadedCustom) return Promise.resolve(loadedCustom);
  if (!customLoad) {
    customLoad = import("./customIconPack").then(
      (module) => {
        loadedCustom = module.customIconPack;
        notifyFamilyListeners();
        return module.customIconPack;
      },
      (error: unknown) => {
        customLoad = undefined;
        throw error;
      },
    );
  }
  return customLoad;
});

/// Calls `listener` when the page's icon family changes or the custom overlay finishes loading;
/// one observer serves every subscriber.
export function subscribeIconFamily(listener: () => void): () => void {
  familyListeners.add(listener);
  if (!stopFamilyObserver && typeof document !== "undefined") {
    stopFamilyObserver = observeRootAttributes(document, ["data-icon-family"], () => {
      if (documentIconFamily() === "custom" && !loadedCustom) void loadCustomIconPack();
      notifyFamilyListeners();
    });
  }
  return () => {
    familyListeners.delete(listener);
    if (familyListeners.size === 0) {
      stopFamilyObserver?.();
      stopFamilyObserver = null;
    }
  };
}

/// The name whose drawing stands in for an unknown icon.
export const MISSING_ICON = "icon.missing";

/// The layers `name` draws in `style`, or null when the pack has no such icon. The Cat drawing replaces
/// Line only; selected icons stay Solid.
export function resolveIcon(pack: IconPack, name: string, style: IconStyle, accent: IconAccent): IconLayer[] | null {
  const drawing = Object.hasOwn(pack.icons, name) ? pack.icons[name] : undefined;
  if (!drawing) return null;
  if (style === "line" && accent === "cat" && drawing.cat) return drawing.cat;
  return drawing[style];
}
