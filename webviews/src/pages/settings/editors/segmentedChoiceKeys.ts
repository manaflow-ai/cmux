// Crisp 2-3 option choice keys rendered as inline segmented controls (`SegmentedChoiceEditor.tsx`)
// matching Appearance > Density's `.crafted-seg` pill rather than a 2-click dropdown menu.
// Kept in a separate `.ts` module so `Editor.tsx` and `SegmentedChoiceEditor.tsx` preserve Fast Refresh.
export const SEGMENTED_CHOICE_KEYS: ReadonlySet<string> = new Set([
  "notifications.delivery.permissionRequest",
  "notifications.delivery.question",
  "notifications.delivery.blocked",
  "notifications.delivery.taskComplete",
  "notifications.attention.mark",
  "window.titlebar",
  "window.titlebarButtons",
  "window.settingsPresentation",
  "appearance.fontSmoothing",
  "appearance.liveWallpaperFrameRate",
  "ui.animationSpeed",
  "sidebar.textSize",
  "tabs.overflow",
  "layout.newPanePlacement",
  "appearance.borders",
  "agentPane.display.streaming",
  "agentPane.display.layout.header",
  "agentPane.display.minimap",
  "agentPane.composerLook",
  "agentPane.attachmentView",
  "agentPane.display.unreadBanner",
  "agentPane.editedFiles.show",
  "browser.defaultEngine",
  "app.keyStyle",
  "tabs.commandDigits",
  "sidebar.cmd9",
  "agentPane.newChatsIn",
  "agentPane.sessionWorktrees",
  "agents.defaultPermissionMode",
  "agents.appControl",
]);

export function isSegmentedChoiceKey(key: string): boolean {
  return SEGMENTED_CHOICE_KEYS.has(key);
}

/** Compact English labels when a schema choice label is slightly verbose for a compact segment pill. */
export const SEGMENTED_SHORT_LABELS: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  "layout.newPanePlacement": {
    tab: "Tab",
    split: "Split",
  },
  "agentPane.display.streaming": {
    words: "Words",
    lines: "Lines",
    instant: "Instant",
  },
  "agentPane.composerLook": {
    auto: "Auto",
    studio: "Studio",
  },
  "agentPane.attachmentView": {
    inline: "Inline",
    strip: "Strip",
    both: "Both",
  },
  "sidebar.cmd9": {
    last: "Last",
    ninth: "9th",
  },
  "agentPane.sessionWorktrees": {
    off: "Off",
    shared: "Shared",
    project: "Project",
  },
  "agents.defaultPermissionMode": {
    fullAccess: "Full",
    standard: "Default",
    ask: "Ask",
  },
  "agents.appControl": {
    change: "Change",
    read: "Read Only",
  },
};
