// Bounded intent preloading and lazy chunk boundaries for closed composer context popups.
// Keeps EnvironmentPickerContent and FolderPopoverContent (+ SourcePicker, cascadeSubmenu,
// rowPresence) out of agent-pane's cold startup graph while preloading on pointer-enter/focus
// so clicking the chip opens with zero chunk-fetch delay.
import { lazy } from "react";

type FolderContentModule = typeof import("./FolderPopoverContent");
type EnvironmentContentModule = typeof import("./EnvironmentPickerContent");

// Strictly bounded O(1) module-promise slots (2 fixed entries, cleared on failure for retry).
let folderPopoverPromise: Promise<FolderContentModule> | null = null;
let environmentPickerPromise: Promise<EnvironmentContentModule> | null = null;

export function preloadFolderPopover(): Promise<FolderContentModule> {
  if (!folderPopoverPromise) {
    folderPopoverPromise = import("./FolderPopoverContent").catch((error: unknown) => {
      folderPopoverPromise = null;
      throw error;
    });
  }
  return folderPopoverPromise;
}

export function preloadEnvironmentPicker(): Promise<EnvironmentContentModule> {
  if (!environmentPickerPromise) {
    environmentPickerPromise = import("./EnvironmentPickerContent").catch((error: unknown) => {
      environmentPickerPromise = null;
      throw error;
    });
  }
  return environmentPickerPromise;
}

export function hasPreloadedFolderPopover(): boolean {
  return folderPopoverPromise !== null;
}

export function hasPreloadedEnvironmentPicker(): boolean {
  return environmentPickerPromise !== null;
}

export const LazyFolderPopoverContent = lazy(() =>
  preloadFolderPopover().then((mod) => ({ default: mod.FolderPopoverContent })),
);

export const LazyEnvironmentPickerContent = lazy(() =>
  preloadEnvironmentPicker().then((mod) => ({ default: mod.EnvironmentPickerContent })),
);
