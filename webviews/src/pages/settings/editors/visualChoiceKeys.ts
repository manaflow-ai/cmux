// Visual thumbnail choice keys: purely visual/spatial settings rendered as miniature diagram tiles
// (`VisualChoiceEditor.tsx`) instead of text-only dropdown menus. Kept in a separate `.ts` module
// so `Editor.tsx` and `VisualChoiceEditor.tsx` preserve Fast Refresh boundaries.
export const VISUAL_CHOICE_KEYS: ReadonlySet<string> = new Set([
  "appearance.mode",
  "appearance.backgroundBlur",
  "appearance.statusIndicator.style",
  "sidebar.side",
  "appearance.sidebarSurface",
  "workspaceColors.indicatorStyle",
  "tabs.barPosition",
  "appearance.chromeStyle",
  "layout.splitSizing",
  "agentPane.display.layout.composer",
]);

export function isVisualChoiceKey(key: string): boolean {
  return VISUAL_CHOICE_KEYS.has(key);
}

/** Compact English tile captions when the schema's full choice label is wider than a thumbnail tile. */
export const VISUAL_SHORT_LABELS: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  "appearance.mode": {
    system: "System",
    light: "Light",
    dark: "Dark",
  },
  "appearance.backgroundBlur": {
    frosted: "Frosted",
    glass: "Glass",
    "glass-clear": "Clear",
    none: "None",
  },
  "appearance.statusIndicator.style": {
    arc: "Arc",
    native: "Native",
    dot: "Dot",
    braille: "Braille",
    none: "None",
  },
  "appearance.sidebarSurface": {
    same: "Same",
    separate: "Separate",
  },
  "workspaceColors.indicatorStyle": {
    glass: "Glass",
    dot: "Dot",
    leftRail: "Rail",
    fill: "Fill",
  },
  "appearance.chromeStyle": {
    flat: "Flat",
    shell: "Shell",
    "connected-tab-sheet": "Tab Sheet",
  },
  "layout.splitSizing": {
    even: "Even",
    halve: "Halve",
  },
};
