// l10n-allow-file: sample tunables for the browser dev loop and the gallery, not shipped UI.
// An in-memory `cmux.debug.tunables` provider. It is not the backend: the app's TunableStore and
// DebugSettingsModel own values, search, clamping and the exports. The mock keeps the same op
// contract so the page runs without the app (`/debug-settings/?mock`, the gallery).
import { pageError, type PageClient, type PageHandler } from "../shared/pageClient";
import { MockPageStreams } from "../shared/pageStreams";
import { formatNumber } from "./TunableControl";
import type { MockDevKnobs } from "./mockDevKnobs";
import {
  DebugTunablesOps,
  DevKnobsOps,
  type DevKnobValue,
  type DebugSettingsState,
  type HangsInfo,
  type TunableControl,
  type TunableRow,
  type TunableValue,
} from "./types";

export interface MockTunable {
  key: string;
  section: string;
  label: string;
  help: string;
  control: TunableControl;
  default: TunableValue;
  /** Read only at launch: the row says it needs a relaunch. */
  launch?: boolean;
}

export interface MockSection {
  id: string;
  title: string;
  symbol: string;
}

export const SAMPLE_SECTIONS: MockSection[] = [
  { id: "dropOverlay", title: "Drop Overlay", symbol: "square.dashed.inset.filled" },
  { id: "springs", title: "Springs", symbol: "waveform.path" },
  { id: "glass", title: "Glass and Overlays", symbol: "drop" },
  { id: "browser", title: "Browser", symbol: "globe" },
  { id: "pages", title: "Pages", symbol: "doc.richtext" },
  { id: "hangs", title: "Hangs", symbol: "exclamationmark.triangle" },
];

/** Two recent hangs: one the app came back from, one it was killed in. */
export const SAMPLE_HANGS: HangsInfo = {
  section: "hangs",
  title: "Recent hangs",
  folder: "~/Library/Logs/com.cmuxterm.app.nightly/hangs",
  empty: "No main-thread hangs recorded.",
  show_folder: "Show Folder",
  reveal: "Show in Finder",
  copy: "Copy",
  items: [
    {
      path: "/Users/me/Library/Logs/com.cmuxterm.app.nightly/hangs/hang-2026-10-22T00-42-10.123Z.txt",
      started_text: "Oct 22, 2026 at 12:42:10 AM",
      duration_text: "6.4 s",
      ongoing: false,
      frames: [
        "libsystem_kernel.dylib __psynch_mutexwait + 8",
        "libsystem_pthread.dylib _pthread_mutex_firstfit_lock_wait + 84",
        "CmuxNextApp SessionStore.flush() + 212",
        "CmuxNextApp AppDelegate.applicationDidBecomeActive(_:) + 96",
      ],
    },
    {
      path: "/Users/me/Library/Logs/com.cmuxterm.app.nightly/hangs/hang-2026-10-21T18-03-55.870Z.txt",
      started_text: "Oct 21, 2026 at 6:03:55 PM",
      duration_text: "at least 32.0 s, still blocked when written",
      ongoing: true,
      frames: ["libsystem_kernel.dylib mach_msg2_trap + 8", "CmuxNextApp +0x4f2a10"],
    },
  ],
};

const SWATCHES = [
  { value: "textPrimary", title: "textPrimary", swatch: "#E6E6E6" },
  { value: "glassTint", title: "glassTint", swatch: "#8A8F98" },
  { value: "attention", title: "attention", swatch: "#E5A50A" },
  { value: "danger", title: "danger", swatch: "#E5484D" },
];

export const SAMPLE_TUNABLES: MockTunable[] = [
  {
    key: "drop.overlay.opacity",
    section: "dropOverlay",
    label: "Opacity",
    help: "How strongly the drop target shows while a tab is dragged.",
    control: { type: "number", min: 0, max: 1, step: 0.05, unit: "fraction" },
    default: 1,
  },
  {
    key: "drop.overlay.inset",
    section: "dropOverlay",
    label: "Inset",
    help: "Space between the pane edge and the drop target.",
    control: { type: "number", min: 0, max: 24, step: 0.5, unit: "points" },
    default: 6,
  },
  {
    key: "drop.overlay.color",
    section: "dropOverlay",
    label: "Fill color",
    help: "Theme role of the drop target fill.",
    control: { type: "color", options: SWATCHES },
    default: "glassTint",
  },
  {
    key: "motion.spring.move",
    section: "springs",
    label: "Move",
    help: "Spring of panes and tabs that move to a new place.",
    control: {
      type: "spring",
      response: { min: 0.02, max: 1, step: 0.005, unit: "seconds", label: "Response" },
      damping: { min: 1, max: 1.2, step: 0.01, unit: "multiplier", label: "Damping" },
    },
    default: { response: 0.32, dampingFraction: 1 },
  },
  {
    key: "browser.omnibar.glassDesign",
    section: "browser",
    label: "Omnibar glass design",
    help: "The address bar's look while it is focused.",
    control: {
      type: "choice",
      options: [
        { value: "flat", title: "Flat" },
        { value: "glass", title: "Liquid Glass" },
        { value: "tinted", title: "Tinted glass" },
      ],
    },
    default: "glass",
  },
  {
    key: "browser.omnibar.glass.tint",
    section: "browser",
    label: "Omnibar tint",
    help: "Tint strength of the focused address bar glass.",
    control: { type: "number", min: 0, max: 1, step: 0.01, unit: "fraction" },
    default: 0.18,
  },
  {
    key: "browser.omnibar.glass.radius",
    section: "browser",
    label: "Omnibar corner radius",
    help: "Corner radius of the focused address bar.",
    control: { type: "number", min: 0, max: 24, step: 0.5, unit: "points" },
    default: 10,
  },
  {
    key: "browser.omnibar.glass.shadow",
    section: "browser",
    label: "Omnibar shadow",
    help: "Draws a soft shadow under the focused address bar.",
    control: { type: "bool", on: "On", off: "Off" },
    default: true,
  },
  {
    key: "diagnostics.hangFiles",
    section: "hangs",
    label: "Write a file for each main-thread hang",
    help: "When the main thread is blocked for 2 seconds, the watchdog writes its stack to ~/Library/Logs/<bundle id>/hangs.",
    control: { type: "bool", on: "On", off: "Off" },
    default: true,
  },
];

const UNIT_TEXT: Record<string, (value: number) => string> = {
  points: (value) => `${formatNumber(value)} pt`,
  seconds: (value) => `${formatNumber(value)} s`,
  fraction: (value) => `${formatNumber(Math.round(value * 1000) / 10)}%`,
  multiplier: (value) => `${formatNumber(value)}×`,
  pointsPerSecond: (value) => `${formatNumber(value)} pt/s`,
  count: (value) => formatNumber(value),
};

function display(value: TunableValue, control: TunableControl): string {
  if (typeof value === "number")
    return control.type === "number" ? UNIT_TEXT[control.unit]!(value) : formatNumber(value);
  if (typeof value === "boolean") return control.type === "bool" ? (value ? control.on : control.off) : String(value);
  if (typeof value === "string") {
    if (control.type === "choice" || control.type === "color")
      return control.options.find((option) => option.value === value)?.title ?? value;
    return value;
  }
  return `${formatNumber(value.response)} s / ${formatNumber(value.dampingFraction)}`;
}

function clamp(value: unknown, control: TunableControl): TunableValue | null {
  switch (control.type) {
    case "number":
      return typeof value === "number" && Number.isFinite(value)
        ? Math.min(Math.max(value, control.min), control.max)
        : null;
    case "bool":
      return typeof value === "boolean" ? value : null;
    case "choice":
    case "color":
      return typeof value === "string" && control.options.some((option) => option.value === value) ? value : null;
    case "spring": {
      const spring = value as { response?: unknown; dampingFraction?: unknown } | null;
      if (typeof spring?.response !== "number" || typeof spring.dampingFraction !== "number") return null;
      return {
        response: Math.min(Math.max(spring.response, 0.02), 2),
        dampingFraction: Math.min(Math.max(spring.dampingFraction, 0.1), 1.5),
      };
    }
  }
}

const same = (a: TunableValue, b: TunableValue) => JSON.stringify(a) === JSON.stringify(b);

export class MockDebugTunablesProvider implements PageClient {
  readonly calls: Array<{ op: string; params: unknown }> = [];
  readonly overrides = new Map<string, TunableValue>();
  readonly page = new MockPageStreams();
  query = "";
  selection = "all";
  notice?: string;
  /** Set to make every call reject as if the host went away. */
  offline = false;
  hangs: HangsInfo = SAMPLE_HANGS;
  /** A DEV build's dev knobs; absent, as in NIGHTLY, the page shows none. */
  devKnobs?: MockDevKnobs;
  /** `hud`: the page as the floating dev knobs HUD. */
  view?: "page" | "hud";
  private readonly changed = new Set<(data: unknown, seq: number) => void>();
  private readonly handlers = new Map<string, PageHandler>();
  private seq = 0;

  constructor(
    readonly tunables: MockTunable[] = SAMPLE_TUNABLES,
    readonly sections: MockSection[] = SAMPLE_SECTIONS,
    overrides: Record<string, TunableValue> = {},
  ) {
    for (const [key, value] of Object.entries(overrides)) this.overrides.set(key, value);
  }

  async call<R>(op: string, params: unknown): Promise<R> {
    this.calls.push({ op, params });
    if (this.offline) throw pageError("cmux.protocol.closed", "The app is not connected.", true);
    const fields = (params ?? {}) as Record<string, unknown>;
    switch (op) {
      case DebugTunablesOps.state:
        break;
      case DebugTunablesOps.viewSet:
        if (typeof fields.selection === "string") {
          this.query = "";
          this.selection = fields.selection;
        }
        if (typeof fields.query === "string") this.query = fields.query;
        break;
      case DebugTunablesOps.set: {
        const tunable = this.tunables.find((entry) => entry.key === fields.key);
        if (!tunable) throw pageError("cmux.protocol.invalid_params", "unknown key");
        if (fields.value === null || fields.value === undefined) this.overrides.delete(tunable.key);
        else {
          const value = clamp(fields.value, tunable.control);
          if (value === null) throw pageError("cmux.protocol.invalid_params", "value does not fit");
          if (same(value, tunable.default)) this.overrides.delete(tunable.key);
          else this.overrides.set(tunable.key, value);
        }
        this.notice = undefined;
        break;
      }
      case DebugTunablesOps.reset:
        if (fields.all === true) {
          this.overrides.clear();
          this.notice = "Every tunable is back to its default.";
        } else if (typeof fields.section === "string") {
          for (const tunable of this.tunables)
            if (tunable.section === fields.section) this.overrides.delete(tunable.key);
          this.notice = `Reset ${this.sections.find((section) => section.id === fields.section)?.title ?? fields.section}.`;
        } else if (typeof fields.key === "string") this.overrides.delete(fields.key);
        break;
      case DebugTunablesOps.export: {
        const changes = [...this.overrides.entries()];
        const swift = fields.format === "swift";
        this.notice =
          changes.length === 0
            ? "Nothing differs from the defaults."
            : swift
              ? `Copied Swift defaults (${changes.length}).`
              : `Copied changed values as JSON (${changes.length}).`;
        this.emit();
        const text = swift
          ? changes.map(([key, value]) => `${key}: ${JSON.stringify(value)}`).join("\n")
          : JSON.stringify(Object.fromEntries(changes), null, 2);
        return { text } as R;
      }
      case DebugTunablesOps.hangsReveal:
        return {} as R;
      case DebugTunablesOps.hangsCopy:
        return { text: `cmux main-thread hang\n${String(fields.path)}` } as R;
      case "cmux.app.clipboard.write":
        return {} as R;
      case DevKnobsOps.set:
      case DevKnobsOps.preset:
      case DevKnobsOps.profile:
      case DevKnobsOps.hud: {
        const knobs = this.devKnobs;
        if (!knobs) throw pageError("cmux.protocol.unknown_op", op);
        try {
          if (op === DevKnobsOps.set) knobs.set(String(fields.key), (fields.value ?? null) as DevKnobValue | null);
          else if (op === DevKnobsOps.preset) knobs.applyPreset(String(fields.preset));
          else if (op === DevKnobsOps.profile)
            // The app relaunches on the profile; the mock only names it.
            knobs.profile = fields.action === "fresh" ? `fresh-${Math.floor(Date.now() / 1000)}` : "default";
          else knobs.hudOpen = fields.open === true;
        } catch (error) {
          throw pageError("cmux.protocol.invalid_params", error instanceof Error ? error.message : String(error));
        }
        break;
      }
      default:
        throw pageError("cmux.protocol.unknown_op", op);
    }
    if (op !== DebugTunablesOps.state) this.emit();
    return this.state() as R;
  }

  async subscribe<E>(stream: string, onEvent: (data: E, seq: number) => void): Promise<() => void> {
    const page = this.page.subscribe(stream, onEvent as (data: unknown, seq: number) => void);
    if (page) return page;
    if (stream !== DebugTunablesOps.changed) throw pageError("cmux.protocol.unknown_op", stream);
    const listener = onEvent as (data: unknown, seq: number) => void;
    this.changed.add(listener);
    return () => void this.changed.delete(listener);
  }

  handle(op: string, handler: PageHandler): () => void {
    this.handlers.set(op, handler);
    return () => void this.handlers.delete(op);
  }

  private emit(): void {
    const state = this.state();
    for (const listener of this.changed) listener({ state }, ++this.seq);
  }

  private row(tunable: MockTunable): TunableRow {
    const value = this.overrides.get(tunable.key) ?? tunable.default;
    return {
      key: tunable.key,
      section: tunable.section,
      label: tunable.label,
      help: tunable.help,
      control: tunable.control,
      value,
      default: tunable.default,
      changed: !same(value, tunable.default),
      value_text: display(value, tunable.control),
      default_text: `Default: ${display(tunable.default, tunable.control)}`,
      ...(tunable.launch ? { relaunch_text: "Needs a relaunch" } : {}),
    };
  }

  state(): DebugSettingsState {
    const rows = this.tunables.map((tunable) => this.row(tunable));
    const needle = this.query.trim().toLowerCase();
    const visible = rows.filter((row) => {
      if (needle) {
        const hit = [row.key, row.label, row.help].some((text) => text.toLowerCase().includes(needle));
        return hit && (this.selection !== "changed" || row.changed);
      }
      if (this.selection === "all") return true;
      if (this.selection === "changed") return row.changed;
      return row.section === this.selection;
    });
    return {
      query: this.query,
      selection: this.selection,
      total: rows.length,
      changed: rows.filter((row) => row.changed).length,
      visible: visible.length,
      notice: this.notice,
      hangs: this.hangs,
      ...(this.devKnobs ? { devKnobs: this.devKnobs.state() } : {}),
      ...(this.view ? { view: this.view } : {}),
      sections: this.sections.map((section) => ({
        ...section,
        count: rows.filter((row) => row.section === section.id).length,
        changed: rows.filter((row) => row.section === section.id && row.changed).length,
      })),
      groups: this.sections
        .map((section) => ({
          id: section.id,
          title: section.title,
          rows: visible.filter((row) => row.section === section.id),
        }))
        .filter((group) => group.rows.length > 0),
    };
  }
}
