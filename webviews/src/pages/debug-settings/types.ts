// Wire types of the `cmux.debug.tunables` page namespace. The Swift tunable registry
// (CmuxNextDesign Tunables, TunableCatalog) is the source of truth; DebugSettingsModel+Page.swift
// encodes it. The page draws every row from `control`, so a new tunable needs no page code.

export type TunableUnit = "points" | "seconds" | "fraction" | "multiplier" | "pointsPerSecond" | "count";

export interface NumberLimits {
  min: number;
  max: number;
  step: number;
  unit: TunableUnit;
}

export interface SpringLimits extends NumberLimits {
  label: string;
}

export interface ChoiceOption {
  value: string;
  title: string;
  /** Color choices: the role's color in the window theme (`#RRGGBB`). */
  swatch?: string;
}

export type TunableControl =
  | ({ type: "number" } & NumberLimits)
  | { type: "bool"; on: string; off: string }
  | { type: "choice"; options: ChoiceOption[] }
  | { type: "color"; options: ChoiceOption[] }
  | { type: "spring"; response: SpringLimits; damping: SpringLimits };

export interface SpringValue {
  response: number;
  dampingFraction: number;
}

export type TunableValue = number | boolean | string | SpringValue;

export interface TunableRow {
  key: string;
  section: string;
  label: string;
  help: string;
  control: TunableControl;
  value: TunableValue;
  default: TunableValue;
  changed: boolean;
  /** The value as the Swift window shows it (unit, option title). */
  value_text: string;
  /** "Default: …", localized. */
  default_text: string;
  /** "Needs a relaunch", localized, on a key the app reads only at launch; absent otherwise. */
  relaunch_text?: string;
}

export interface TunableSectionInfo {
  id: string;
  title: string;
  /** SF Symbol name (the native sidebar's icon). */
  symbol: string;
  count: number;
  changed: number;
}

export interface TunableGroup {
  id: string;
  title: string;
  rows: TunableRow[];
}

/** One recent main-thread hang file (HangFileTunables.pageJSON in the app). */
export interface HangItem {
  path: string;
  started_text: string;
  duration_text: string;
  /** The file was last written while the main thread was still blocked. */
  ongoing: boolean;
  /** The main thread's innermost frames. */
  frames: string[];
}

/** The watchdog's hang files, drawn under the tunable section `section`. Text comes from the app. */
export interface HangsInfo {
  section: string;
  title: string;
  folder: string;
  empty: string;
  show_folder: string;
  reveal: string;
  copy: string;
  items: HangItem[];
}

/** `cmux.debug.tunables.state`: the view state the app owns and the rows it shows. */
export interface DebugSettingsState {
  query: string;
  /** `all`, `changed` or a section id. */
  selection: string;
  total: number;
  changed: number;
  visible: number;
  sections: TunableSectionInfo[];
  groups: TunableGroup[];
  notice?: string;
  /** Absent in an app without hang files. */
  hangs?: HangsInfo;
  /** The DEV build's dev knobs (cmux-config dev_knobs.rs); absent in NIGHTLY and Release. */
  devKnobs?: DevKnobsState;
  /** `hud`: the small always-on-top dev knobs panel. Absent: the page. */
  view?: "page" | "hud";
}

// Dev knobs: the Rust catalog (`devKnobs.catalog`) and the file's values (`devKnobs.read`), as the
// Swift provider passes them through. The page draws every knob from the catalog's data.

export type DevKnobKind = "toggle" | "int" | "choice" | "name" | "flags";
export type DevKnobWired = "live" | "partial" | "stub";
/** A knob's value: a toggle's bool, an int, a choice or name's string, a flags object. */
export type DevKnobValue = boolean | number | string | Record<string, boolean>;

export interface DevKnob {
  key: string;
  section: string;
  title: string;
  help: string;
  kind: DevKnobKind;
  min?: number;
  max?: number;
  step?: number;
  unit?: string;
  choices?: string[];
  default: DevKnobValue;
  wired: DevKnobWired;
  /** What applies it: `app`, `process`, `daemon`, `disk`, `relaunch`. */
  consumer: string;
}

export interface DevKnobSection {
  id: string;
  title: string;
  knobs: DevKnob[];
}

export interface DevKnobPreset {
  id: string;
  title: string;
  summary: string;
  values: Record<string, DevKnobValue>;
}

export interface DevKnobsCatalog {
  version: number;
  sections: DevKnobSection[];
  presets: DevKnobPreset[];
}

export interface DevKnobProblem {
  /** The knob it names; null for the file as a whole. */
  key: string | null;
  message: string;
}

export interface DevKnobsRead {
  /** Every knob's value, defaults included. */
  values: Record<string, DevKnobValue>;
  /** The values that differ from their defaults. */
  changed: Record<string, DevKnobValue>;
  /** The preset the values are exactly (`off` when nothing is changed), else null. */
  preset: string | null;
  active: boolean;
  problems: DevKnobProblem[];
}

/** A helper process the app runs for the knobs (`load`: CPU and RAM, `agents`: fake agents). */
export interface DevKnobProcess {
  id: "load" | "agents" | (string & {});
  running: boolean;
  pid?: number;
  error?: string;
}

export interface DevKnobsState {
  catalog: DevKnobsCatalog;
  read: DevKnobsRead;
  processes: DevKnobProcess[];
  /** Why a part of the plan could not be made, as a person reads it. */
  notes: string[];
  /** The data profile the app runs on; `default` is the build's own. */
  profile: string;
  /** `dev-knobs.json`'s path, when the file exists. */
  file: string | null;
}

/** The sidebar selection of the dev knobs. */
export const DEV_KNOBS_SELECTION = "dev-knobs";

export const DevKnobsOps = {
  set: "cmux.debug.knobs.set",
  preset: "cmux.debug.knobs.preset",
  profile: "cmux.debug.knobs.profile",
  hud: "cmux.debug.knobs.hud",
} as const;

export const DebugTunablesOps = {
  state: "cmux.debug.tunables.state",
  viewSet: "cmux.debug.tunables.view.set",
  set: "cmux.debug.tunables.set",
  reset: "cmux.debug.tunables.reset",
  export: "cmux.debug.tunables.export",
  hangsReveal: "cmux.debug.tunables.hangs.reveal",
  hangsCopy: "cmux.debug.tunables.hangs.copy",
  changed: "cmux.debug.tunables.changed",
} as const;

/** The native op for the pasteboard, when the page origin cannot use the async clipboard. */
export const CLIPBOARD_WRITE = "cmux.app.clipboard.write";
