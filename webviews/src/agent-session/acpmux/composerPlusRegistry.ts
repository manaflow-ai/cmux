import { translate, type Translate } from "./i18n";
import { shownName, type SlashCommand } from "./slashCommands";
import { PLUS_RECENT_COMMANDS } from "./recentCommands";
import { releaseFlagOn } from "../../experiments/releaseFlags";

/**
 * The + menu's groups, top to bottom (Leo, 2026-10-31: "our + button is bad" / "inside chat and in
 * the composer it's bad"; the reference is ChatGPT's + menu): attach first, then the composer's own
 * actions (Plan, Goal, the project, @), then a few recent commands and the one "Commands and
 * skills…" row, then the searches, then the host's catalog groups. Skills are never listed here
 * whole (Leo, 2026-11-01: "our + button results are still really bad"): they live under / (the
 * slash list), which "Commands and skills…" opens; at most PLUS_RECENT_COMMANDS recent ones show.
 */
export const COMPOSER_PLUS_SECTIONS = [
  "attach",
  "add",
  "commands",
  "files",
  "tools",
  "apps",
  "sessions",
  "tabs",
] as const;
export type ComposerPlusSection = (typeof COMPOSER_PLUS_SECTIONS)[number];

export type ComposerPlusAction =
  | { kind: "command"; id: string; modeId?: string }
  | { kind: "slash"; command: SlashCommand };

export type ComposerPlusEntry = {
  id: string;
  section: ComposerPlusSection;
  name: string;
  description: string;
  icon: string;
  keywords: readonly string[];
  action: ComposerPlusAction;
};

export type ComposerPlusExtension = Omit<ComposerPlusEntry, "section"> & {
  section: Exclude<ComposerPlusSection, "attach" | "add" | "commands">;
};

export type ComposerPlusRegistryOptions = {
  commands?: readonly SlashCommand[];
  translate?: Translate;
  canCapture?: boolean;
  /// Record Screen…: the chat reads a recording kept on this Mac (a chat here).
  canRecord?: boolean;
  canChooseProject?: boolean;
  planMode?: { id: string; name: string; description: string };
  /** The commands picked last that this chat's agent advertises, most recent first (recentCommands.ts). */
  recentCommands?: readonly SlashCommand[];
  extensions?: readonly ComposerPlusExtension[];
};

const COMMANDS = {
  attachFiles: "composer.attachFiles",
  attachScreenshot: "composer.attachScreenshot",
  attachWindow: "composer.attachWindow",
  recordScreen: "composer.recordScreen",
  chooseProject: "composer.chooseProject",
  planMode: "composer.planMode",
  mention: "composer.mention",
  commands: "composer.commands",
  searchFiles: "searchFiles",
} as const;

const COMMAND_IDS: ReadonlySet<string> = new Set(Object.values(COMMANDS));
const NATIVE_SECTIONS: ReadonlySet<string> = new Set(["tools", "apps", "sessions", "tabs"]);
const NATIVE_ICONS: Readonly<Record<string, string>> = {
  openBrowser: "browser",
  computerUseFocus: "computeruse.observe",
  "palette.openCloudPane": "cloud",
  newSurface: "terminal",
  "app.command.run": "apps.stack",
  openSettings: "app.permissions",
  "search.chats": "agent.chat.list",
  "tab.search": "tunable.panes",
};
const CLOUD_RE = /cloud/i;

/// What the host's `composer.capture` takes (AgentPaneCapture.swift): a region, a window, or a
/// recording from the system's Screenshot toolbar.
export type CaptureMode = "screen" | "window" | "video";

/// The + menu's capture rows, by command.
export const CAPTURE_MODES: Readonly<Record<string, CaptureMode | undefined>> = {
  [COMMANDS.attachScreenshot]: "screen",
  [COMMANDS.attachWindow]: "window",
  [COMMANDS.recordScreen]: "video",
};

const staticRows: readonly ComposerPlusEntry[] = [
  {
    id: "add.files",
    section: "attach",
    // Named from the pane's table when the registry is built (`composer.attach`).
    name: "",
    description: "",
    icon: "file",
    keywords: ["attach", "upload", "folder", "files"],
    action: { kind: "command", id: COMMANDS.attachFiles },
  },
];

function extensionKey(entry: ComposerPlusEntry): string {
  return `${entry.section}:${entry.id}`;
}

export function composerPlusRegistry(options: ComposerPlusRegistryOptions = {}): ComposerPlusEntry[] {
  // Every label is the pane's table's, in the app's language (pane-english.test.ts).
  const t: Translate = options.translate ?? translate;
  const text = (key: Parameters<Translate>[0]) => t(key);
  const label = text;
  const description = text;
  const rows: ComposerPlusEntry[] = staticRows.map((row) => ({
    ...row,
    name: label("composer.attach"),
  }));

  if (options.canCapture !== false) {
    rows.push(
      {
        id: "add.screenshot",
        section: "attach",
        name: label("composer.attachScreenshot"),
        description: "",
        icon: "site.permission.camera",
        keywords: ["capture", "screen", "image"],
        action: { kind: "command", id: COMMANDS.attachScreenshot },
      },
      {
        id: "add.window",
        section: "attach",
        name: label("composer.attachWindow"),
        description: "",
        icon: "site.permission.windowmanagement",
        keywords: ["capture", "window", "image"],
        action: { kind: "command", id: COMMANDS.attachWindow },
      },
    );
  }
  // Leo, 2026-11-07: "could we also have a more native screenshot/screensharer (ergonomic
  // one)/video recording of the app type thing/route?" A recording goes as a video link, so it does
  // not wait on the model taking images.
  if (options.canRecord) {
    rows.push({
      id: "add.recording",
      section: "attach",
      name: label("composer.recordScreen"),
      description: "",
      icon: "remote.display",
      keywords: ["record", "recording", "video", "screen recording", "movie", "capture", "bug", "report"],
      action: { kind: "command", id: COMMANDS.recordScreen },
    });
  }

  if (options.planMode) {
    rows.push({
      id: `add.mode.${options.planMode.id}`,
      section: "add",
      name: options.planMode.name,
      description: options.planMode.description,
      icon: "mode.plan",
      keywords: ["plan", "mode", "read", "planning"],
      action: { kind: "command", id: COMMANDS.planMode, modeId: options.planMode.id },
    });
  }

  const goalCommand = options.commands?.find((command) => command.name.toLowerCase() === "goal");
  if (goalCommand) {
    rows.push({
      id: "add.goal",
      section: "add",
      name: label("goal.label"),
      description: description("goal.label"),
      icon: "agent.chat",
      keywords: ["goal", "objective", "task"],
      action: { kind: "slash", command: goalCommand },
    });
  }

  if (options.canChooseProject) {
    rows.push({
      id: "add.project",
      section: "add",
      name: label("composer.chooseFolder"),
      description: "",
      icon: "folder",
      keywords: ["project", "folder", "cwd", "workspace"],
      action: { kind: "command", id: COMMANDS.chooseProject },
    });
  }

  rows.push({
    id: "add.mention",
    section: "add",
    name: label("composer.mention"),
    description: "",
    icon: "composer.mention",
    keywords: ["@", "mention", "file", "chat"],
    action: { kind: "command", id: COMMANDS.mention },
  });

  // At most a few recent commands, then one "Commands and skills…" row that opens the searchable
  // slash list; the rest of the agent's commands and skills are never rows here, however many it
  // advertises.
  const recent = new Set<string>();
  for (const command of options.recentCommands ?? []) {
    if (recent.size === PLUS_RECENT_COMMANDS) break;
    if (recent.has(command.name) || command.name.toLowerCase() === "goal") continue;
    recent.add(command.name);
    rows.push({
      id: `commands.recent.${command.name}`,
      section: "commands",
      name: `/${shownName(command)}`,
      description: command.descriptionKey ? t(command.descriptionKey) : command.description,
      icon: "terminal",
      keywords: [command.name, command.description],
      action: { kind: "slash", command },
    });
  }
  rows.push({
    id: "add.commands",
    section: "commands",
    name: label("composer.plusCommands"),
    description: "",
    icon: "terminal",
    keywords: ["/", "slash", "commands", "skills"],
    action: { kind: "command", id: COMMANDS.commands },
  });

  rows.push({
    id: "files.search",
    section: "files",
    name: label("files.search"),
    description: "",
    icon: "search",
    keywords: ["files", "chats", "search", "context"],
    action: { kind: "command", id: COMMANDS.searchFiles },
  });

  const seen = new Set<string>();
  const out: ComposerPlusEntry[] = [];
  const pushUnique = (list: readonly ComposerPlusEntry[]) => {
    for (let i = 0; i < list.length; i += 1) {
      const entry = list[i]!;
      if (!entry.id || !entry.name.trim()) continue;
      const key = extensionKey(entry);
      if (seen.has(key)) continue;
      seen.add(key);
      out.push(entry);
    }
  };
  pushUnique(rows);
  if (options.extensions && options.extensions.length > 0) pushUnique(options.extensions);
  return out;
}

/**
 * The app's search pages the + menu opens (the ChatGPT desktop app's + searches): the command
 * palette's chats page and its History search page. Both ids are app actions an agent tab may run
 * (AgentPaneModel.paletteActions); a host that cannot run them leaves these rows out.
 */
export const PLUS_SEARCH_ACTIONS = { chats: "agentPane.searchChats", pages: "history.search" } as const;

export function composerPlusSearchExtensions(t: Translate = translate): ComposerPlusExtension[] {
  return [
    {
      id: PLUS_SEARCH_ACTIONS.chats,
      section: "files",
      name: t("sidebar.search"),
      description: t("composer.plusChatsHint"),
      icon: "agent.chat.list",
      keywords: ["chats", "conversations", "search"],
      action: { kind: "command", id: PLUS_SEARCH_ACTIONS.chats },
    },
    {
      id: PLUS_SEARCH_ACTIONS.pages,
      section: "files",
      name: t("composer.plusSearchPages"),
      description: t("composer.plusPagesHint"),
      icon: "history",
      keywords: ["pages", "history", "browser", "web", "search"],
      action: { kind: "command", id: PLUS_SEARCH_ACTIONS.pages },
    },
  ];
}

export function composerPlusSections(
  entries: readonly ComposerPlusEntry[],
): Map<ComposerPlusSection, ComposerPlusEntry[]> {
  const sections = new Map<ComposerPlusSection, ComposerPlusEntry[]>();
  for (let i = 0; i < COMPOSER_PLUS_SECTIONS.length; i += 1) {
    sections.set(COMPOSER_PLUS_SECTIONS[i]!, []);
  }
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    sections.get(entry.section)?.push(entry);
  }
  return sections;
}

export const COMPOSER_PLUS_MOTION = "none" as const;

export function isComposerCommand(id: string): boolean {
  return COMMAND_IDS.has(id);
}

export function runComposerPlusAction(
  action: ComposerPlusAction,
  handlers: {
    command(id: string, modeId?: string): void;
    extension?(id: string): void;
    slash(command: SlashCommand): void;
  },
): boolean {
  if (action.kind === "slash") {
    handlers.slash(action.command);
    return true;
  }
  if (isComposerCommand(action.id)) {
    handlers.command(action.id, action.modeId);
    return true;
  }
  if (!handlers.extension) return false;
  handlers.extension(action.id);
  return true;
}

export type NativeComposerAction = {
  id: string;
  section: "tools" | "apps" | "sessions" | "tabs";
  name: string;
  description: string;
  icon: string;
};

/** Only the app's narrow, bound catalog rows become + extensions. No page-invented action IDs. */
export function nativeComposerExtensions(value: unknown): ComposerPlusExtension[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const out: ComposerPlusExtension[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const row = value[i];
    if (!row || typeof row !== "object") continue;
    const item = row as Record<string, unknown>;
    if (
      typeof item.id !== "string" ||
      typeof item.section !== "string" ||
      !NATIVE_SECTIONS.has(item.section) ||
      typeof item.name !== "string" ||
      typeof item.description !== "string" ||
      !item.id ||
      !item.name.trim() ||
      !item.description.trim() ||
      // No Cloud row while cmux Cloud is off by release flag (the app also leaves its Cloud actions unbound).
      (CLOUD_RE.test(item.id) && !releaseFlagOn("cloudRelease"))
    ) {
      continue;
    }
    const icon = Object.prototype.hasOwnProperty.call(NATIVE_ICONS, item.id) ? NATIVE_ICONS[item.id]! : "terminal";
    out.push({
      id: item.id,
      section: item.section as NativeComposerAction["section"],
      name: item.name,
      description: item.description,
      icon,
      keywords: [item.name, item.description],
      action: { kind: "command", id: item.id },
    });
  }
  return out;
}
