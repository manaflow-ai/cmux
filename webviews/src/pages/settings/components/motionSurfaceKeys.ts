// Separate module from MotionSurfaceGrid.tsx so Fast Refresh keeps component-only exports
// (scripts/check-refresh-exports.mjs).

export type MotionSurfaceItem = {
  readonly key: string;
  readonly shortLabel: string;
  readonly icon: string;
};

export const MOTION_MASTER_KEY = "ui.animations.enabled";

export const MOTION_SURFACE_ITEMS: readonly MotionSurfaceItem[] = [
  { key: "ui.animations.sidebar", shortLabel: "Sidebar", icon: "sidebar.left" },
  { key: "ui.animations.tabs", shortLabel: "Tabs", icon: "rectangle.tabs" },
  { key: "ui.animations.panes", shortLabel: "Panes and Windows", icon: "rectangle.split.2x1" },
  { key: "ui.animations.overlays", shortLabel: "Menus and Cards", icon: "layers" },
];

export const MOTION_SURFACE_ANCHOR_KEY = MOTION_SURFACE_ITEMS[0]!.key;

export const MOTION_SURFACE_KEY_SET: ReadonlySet<string> = new Set(MOTION_SURFACE_ITEMS.map((item) => item.key));
