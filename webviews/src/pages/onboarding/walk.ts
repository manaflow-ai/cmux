// The intro walk's writes (hq RFD 0057): the look bundles, the trust and noise rows and Tidy, as plain
// data over settings paths. Every click is one `cmux.onboarding.makeItYours.walk` op, which the host
// writes in one publish; Skip puts every path back as it was when the window opened.
//
// A bundle sets a whole look in one click. It writes every path any bundle sets: its own values, and the
// window's opening values for the rest, so moving from one tile to another never leaves the last one's
// settings behind and House is exactly what the person had. Only paths whose value changes are sent.
// No pick flips a default by itself: each row opens on what the settings hold (the shipped value on a
// new Mac), and Tidy is off unless the person already has it.
import type { MakeItYoursState } from "./ops";
import type { WalkTraits } from "./walkLook";

export type WalkValue = string | number | boolean | null;
/** Settings by dotted path; null (or absent): unset, the shipped default. */
export type WalkValues = Record<string, WalkValue>;
export interface WalkWrite {
  path: string;
  /** null removes the setting (its shipped default). */
  value: WalkValue;
}

export const WALK_PATHS = {
  template: "tabs.newTabTemplate",
  density: "appearance.density",
  background: "appearance.background",
  opacity: "appearance.backgroundOpacity",
  material: "appearance.backgroundBlur",
  permission: "agents.defaultPermissionMode",
  desktop: "notifications.desktop",
  sound: "notifications.sound",
  twoTone: "appearance.twoTone",
  calm: "ui.calm",
  animations: "ui.animations.enabled",
  archive: "agents.chats.archiveInactive",
  autoArchive: "workspaces.autoArchive.style",
  settle: "sidebar.settleFinished",
  finishSound: "agentPane.display.finishSound",
  computerUse: "computerUse.mode",
  sendPop: "agentPane.display.sendPop",
  sendScrollsToTop: "agentPane.display.sendScrollsToTop",
  composerLook: "agentPane.composerLook",
  emptyComposer: "agentPane.emptyChatComposerPosition",
  presentation: "agentPane.display.presentation",
  groupBy: "sidebar.groupBy",
  sidebarDensity: "sidebar.density",
  timestamps: "sidebar.showTimestamps",
  drawnMenus: "sidebar.drawnMenus",
  rowDirectory: "sidebar.workspaceRow.directory",
} as const;
const P = WALK_PATHS;

/** What an unset path means (schemas/defaults/cmux-next.json), so an unset value and its default match. */
const SHIPPED: WalkValues = {
  [P.template]: null,
  [P.density]: "cozy",
  [P.background]: null,
  [P.opacity]: null,
  [P.material]: null,
  [P.permission]: "fullAccess",
  [P.desktop]: "unlessFocused",
  [P.sound]: "default",
  [P.twoTone]: "off",
  [P.calm]: "off",
  [P.animations]: true,
  [P.archive]: "never",
  [P.autoArchive]: "manual",
  [P.settle]: false,
  [P.finishSound]: false,
  [P.computerUse]: "fullAccess",
  [P.sendPop]: false,
  [P.sendScrollsToTop]: false,
  [P.composerLook]: "auto",
  [P.emptyComposer]: "bottom",
  [P.presentation]: "transcript",
  [P.groupBy]: "none",
  [P.sidebarDensity]: "compact",
  [P.timestamps]: false,
  [P.drawnMenus]: false,
  [P.rowDirectory]: false,
};

const WALK_PATH_VALUES: readonly string[] = Object.values(P);
const RESTORE_PATHS: readonly string[] = WALK_PATH_VALUES.filter((path) => path !== P.template);

/** The step's settings now, by dotted path: its own choices and the host's `walk` values. */
export function walkValues(choices: MakeItYoursState): WalkValues {
  const walk = (choices.walk ?? {}) as WalkValues;
  const values: WalkValues = {};
  for (let i = 0; i < WALK_PATH_VALUES.length; i += 1) {
    const path = WALK_PATH_VALUES[i]!;
    values[path] = walk[path] ?? null;
  }
  values[P.template] = choices.workStyle === "terminal" ? "terminal" : null;
  values[P.density] = choices.density;
  values[P.background] = choices.background;
  values[P.opacity] = choices.opacitySet ? choices.opacity : null;
  values[P.material] = choices.material;
  return values;
}

const effective = (values: WalkValues, path: string): WalkValue => values[path] ?? SHIPPED[path] ?? null;

/** `target` at `path`, written as the opening value when they mean the same (so the file keeps its
 * own form: an unset default stays unset). */
function resolve(opened: WalkValues, path: string, target: WalkValue): WalkValue {
  return effective(opened, path) === (target ?? SHIPPED[path] ?? null) ? (opened[path] ?? null) : target;
}

function pushIfChanged(out: WalkWrite[], current: WalkValues, path: string, value: WalkValue): void {
  if (effective(current, path) !== (value ?? SHIPPED[path] ?? null)) {
    out.push({ path, value });
  }
}

function singleWrite(current: WalkValues, path: string, value: WalkValue): WalkWrite[] {
  return effective(current, path) !== (value ?? SHIPPED[path] ?? null) ? [{ path, value }] : [];
}

// MARK: Look bundles

export type WalkBundleId = "house" | "codex" | "glasshouse" | "studio" | "quietSolid" | "denseOperator";

export interface WalkBundleDef {
  id: WalkBundleId;
  /** The tile's name and line (Localizable.xcstrings). */
  nameKey: string;
  lineKey: string;
  /** What the one write sets; every other bundle path goes back to its opening value. */
  sets: WalkValues;
  /** How its miniature draws (walkLook.tsx `Miniature`). */
  traits: WalkTraits;
  /** The one look we root for: its tile wears an "Our pick" badge. It is not preselected. */
  pick?: true;
}

const K = "onboarding.makeItYours.bundle.";

/** The six look tiles, House (what the person has) first. Codex and Studio are the app looks: each
 * sets the settings of its whole look in examples/looks (codex/profile, studio) that ship in the app,
 * without the theme files and add-ons a full install brings. Studio is our pick. */
export const LOOK_BUNDLES: readonly WalkBundleDef[] = [
  { id: "house", nameKey: `${K}house`, lineKey: `${K}house.line`, sets: {}, traits: {} },
  {
    id: "codex",
    nameKey: `${K}codex`,
    lineKey: `${K}codex.line`,
    sets: {
      [P.presentation]: "messages",
      [P.composerLook]: "studio",
      [P.groupBy]: "folder",
      [P.sidebarDensity]: "comfortable",
      [P.timestamps]: true,
      [P.density]: "comfortable",
    },
    traits: { messages: true, round: true },
  },
  {
    id: "glasshouse",
    nameKey: `${K}glasshouse`,
    lineKey: `${K}glasshouse.line`,
    sets: { [P.background]: null, [P.material]: "glass-clear", [P.opacity]: 0.9, [P.twoTone]: "off" },
    traits: { glass: true },
  },
  {
    id: "studio",
    nameKey: `${K}studio`,
    lineKey: `${K}studio.line`,
    sets: {
      [P.twoTone]: "auto",
      [P.background]: null,
      [P.composerLook]: "studio",
      [P.emptyComposer]: "center",
      [P.groupBy]: "folder",
      [P.sidebarDensity]: "comfortable",
      [P.timestamps]: true,
      [P.drawnMenus]: true,
      [P.rowDirectory]: true,
    },
    traits: { twoTone: true, round: true, centered: true },
    pick: true,
  },
  {
    id: "quietSolid",
    nameKey: `${K}quietSolid`,
    lineKey: `${K}quietSolid.line`,
    sets: {
      [P.background]: null,
      [P.material]: "none",
      [P.twoTone]: "off",
      [P.calm]: "calm",
      [P.desktop]: "whenInactive",
      [P.permission]: "ask",
    },
    traits: { solid: true },
  },
  {
    id: "denseOperator",
    nameKey: `${K}dense`,
    lineKey: `${K}dense.line`,
    sets: { [P.template]: "terminal", [P.density]: "ultraCompact", [P.animations]: false, [P.sound]: "none" },
    traits: { dense: true },
  },
];

/** Every path some bundle sets. */
const BUNDLE_PATHS = [...new Set(LOOK_BUNDLES.flatMap((bundle) => Object.keys(bundle.sets)))];

function bundleTargetFor(bundle: WalkBundleDef, opened: WalkValues, path: string): WalkValue {
  return Object.hasOwn(bundle.sets, path) ? resolve(opened, path, bundle.sets[path]!) : (opened[path] ?? null);
}

/** The one write that makes `bundle` the look. */
export function bundleWrites(bundle: WalkBundleDef, opened: WalkValues, current: WalkValues): WalkWrite[] {
  const out: WalkWrite[] = [];
  for (let i = 0; i < BUNDLE_PATHS.length; i += 1) {
    const path = BUNDLE_PATHS[i]!;
    pushIfChanged(out, current, path, bundleTargetFor(bundle, opened, path));
  }
  return out;
}

/** The bundle the settings show now (House when nothing changed); null once a row was changed past one. */
export function pickedBundle(opened: WalkValues, current: WalkValues): WalkBundleId | null {
  for (let i = 0; i < LOOK_BUNDLES.length; i += 1) {
    const bundle = LOOK_BUNDLES[i]!;
    let matches = true;
    for (let j = 0; j < BUNDLE_PATHS.length; j += 1) {
      const path = BUNDLE_PATHS[j]!;
      const target = bundleTargetFor(bundle, opened, path);
      if (effective(current, path) !== (target ?? SHIPPED[path] ?? null)) {
        matches = false;
        break;
      }
    }
    if (matches) return bundle.id;
  }
  return null;
}

// MARK: Tidy (a bundle that stacks on any look; off by default)

const TIDY: WalkValues = { [P.archive]: "7d", [P.autoArchive]: "suggest", [P.settle]: true };
const TIDY_PATHS: readonly string[] = Object.keys(TIDY);

export function tidyOn(current: WalkValues): boolean {
  for (let i = 0; i < TIDY_PATHS.length; i += 1) {
    const path = TIDY_PATHS[i]!;
    if (effective(current, path) !== (TIDY[path] ?? SHIPPED[path] ?? null)) return false;
  }
  return true;
}

/** On: the three tidy settings. Off: what was set at open (the shipped values when that was tidy too). */
export function tidyWrites(on: boolean, opened: WalkValues, current: WalkValues): WalkWrite[] {
  const out: WalkWrite[] = [];
  if (on) {
    for (let i = 0; i < TIDY_PATHS.length; i += 1) {
      const path = TIDY_PATHS[i]!;
      pushIfChanged(out, current, path, TIDY[path]!);
    }
    return out;
  }
  const openedTidy = tidyOn(opened);
  for (let i = 0; i < TIDY_PATHS.length; i += 1) {
    const path = TIDY_PATHS[i]!;
    pushIfChanged(out, current, path, openedTidy ? null : (opened[path] ?? null));
  }
  return out;
}

// MARK: Trust: the agents' permission

export type WalkPermission = "ask" | "standard" | "fullAccess";
export const PERMISSIONS: readonly WalkPermission[] = ["ask", "standard", "fullAccess"];
const PERMISSION_SET: ReadonlySet<WalkValue> = new Set(PERMISSIONS);

export function permission(current: WalkValues): WalkPermission {
  const value = effective(current, P.permission);
  return PERMISSION_SET.has(value) ? (value as WalkPermission) : "fullAccess";
}

export function permissionWrites(value: WalkPermission, opened: WalkValues, current: WalkValues): WalkWrite[] {
  return singleWrite(current, P.permission, resolve(opened, P.permission, value));
}

// MARK: Trust: Computer Use (cmux#56827)

/** `computerUse.mode`'s values, Settings' order (most open first). */
export type WalkComputerUse = "fullAccess" | "approvedApps" | "askEveryTime" | "lookOnly" | "off";
export const COMPUTER_USE_MODES: readonly WalkComputerUse[] = [
  "fullAccess",
  "approvedApps",
  "askEveryTime",
  "lookOnly",
  "off",
];
const COMPUTER_USE_SET: ReadonlySet<WalkValue> = new Set(COMPUTER_USE_MODES);

export function computerUse(current: WalkValues): WalkComputerUse {
  const value = effective(current, P.computerUse);
  return COMPUTER_USE_SET.has(value) ? (value as WalkComputerUse) : "fullAccess";
}

export function computerUseWrites(value: WalkComputerUse, opened: WalkValues, current: WalkValues): WalkWrite[] {
  return singleWrite(current, P.computerUse, resolve(opened, P.computerUse, value));
}

// MARK: Noise: the chime when an agent finishes (cmux#56827), a switch of its own

export function finishSoundOn(current: WalkValues): boolean {
  return effective(current, P.finishSound) === true;
}

/** On writes true; off puts back the opening value (unset when that was on too). */
export function finishSoundWrites(on: boolean, opened: WalkValues, current: WalkValues): WalkWrite[] {
  const target = on ? true : finishSoundOn(opened) ? null : (opened[P.finishSound] ?? null);
  return singleWrite(current, P.finishSound, target);
}

// MARK: Noise: banners and sound as one three-way row

export type WalkNoise = "quiet" | "banners" | "bannersSound";
export const NOISES: readonly WalkNoise[] = ["quiet", "banners", "bannersSound"];

export function noise(current: WalkValues): WalkNoise {
  if (effective(current, P.desktop) === "never") return "quiet";
  return effective(current, P.sound) === "none" ? "banners" : "bannersSound";
}

/** Banners keep the opening banner rule (the shipped one when it was off); sound keeps the opening
 * sound (the shipped one when it was none). */
export function noiseWrites(value: WalkNoise, opened: WalkValues, current: WalkValues): WalkWrite[] {
  const desktop =
    value === "quiet" ? "never" : effective(opened, P.desktop) === "never" ? null : (opened[P.desktop] ?? null);
  const sound =
    value === "bannersSound" ? (effective(opened, P.sound) === "none" ? null : (opened[P.sound] ?? null)) : "none";
  const out: WalkWrite[] = [];
  pushIfChanged(out, current, P.desktop, desktop);
  pushIfChanged(out, current, P.sound, sound);
  return out;
}

// MARK: Chat feel: how a sent prompt arrives (design: "Send pop (chat feel)")

/** Pinned (`top`): the sent prompt scrolls to the top with room below for the reply (cmux#56827, Leo:
 * "sent message scrolls to top"), over agentPane.display.sendScrollsToTop; it keeps the pop as opened. */
export type WalkChatFeel = "instant" | "pop" | "top";
export const CHAT_FEELS: readonly WalkChatFeel[] = ["instant", "pop", "top"];

export function chatFeel(current: WalkValues): WalkChatFeel {
  if (effective(current, P.sendScrollsToTop) === true) return "top";
  return effective(current, P.sendPop) === true ? "pop" : "instant";
}

export function chatFeelWrites(value: WalkChatFeel, opened: WalkValues, current: WalkValues): WalkWrite[] {
  const pop = value === "top" ? (opened[P.sendPop] ?? null) : resolve(opened, P.sendPop, value === "pop");
  const out: WalkWrite[] = [];
  pushIfChanged(out, current, P.sendPop, pop);
  pushIfChanged(out, current, P.sendScrollsToTop, resolve(opened, P.sendScrollsToTop, value === "top"));
  return out;
}

// MARK: The screens

/** The walk's four screens, in order: look bundles first (hq RFD 0057). */
export type MakeItYoursScreen = "look" | "work" | "trust" | "tune";
export const MAKE_IT_YOURS_SCREENS: readonly MakeItYoursScreen[] = ["look", "work", "trust", "tune"];

// MARK: Undo and Redo (cmux#56827)

/** The step ops whose clicks the walk's Undo puts back: every row on the four screens. */
export const UNDOABLE_OPS: ReadonlySet<string> = new Set([
  "cmux.onboarding.makeItYours.walk",
  "cmux.onboarding.makeItYours.workStyle",
  "cmux.onboarding.makeItYours.density",
  "cmux.onboarding.makeItYours.background",
  "cmux.onboarding.makeItYours.opacity",
  "cmux.onboarding.makeItYours.material",
]);

/** What takes `current` back to `target`, the settings before a click: the work style as its own op
 * (the host reads the first chat from it), every other path as one walk write. */
export function restoreWrites(
  target: WalkValues,
  current: WalkValues,
): { workStyle: "gui" | "terminal" | null; writes: WalkWrite[] } {
  const writes: WalkWrite[] = [];
  for (let i = 0; i < RESTORE_PATHS.length; i += 1) {
    const path = RESTORE_PATHS[i]!;
    pushIfChanged(writes, current, path, target[path] ?? null);
  }
  const workStyle =
    effective(target, P.template) === effective(current, P.template)
      ? null
      : target[P.template] === "terminal"
        ? "terminal"
        : "gui";
  return { workStyle, writes };
}

/** The walk's history: the settings before each click, and the ones Undo stepped back from. */
export interface WalkHistory {
  past: WalkValues[];
  future: WalkValues[];
}
export const EMPTY_HISTORY: WalkHistory = { past: [], future: [] };
