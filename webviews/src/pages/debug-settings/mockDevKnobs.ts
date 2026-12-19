// l10n-allow-file: a copy of the Rust dev knobs catalog for the browser dev loop and the gallery, not shipped UI.
// In-memory dev knobs for `/debug-settings/?mock` and the gallery. It is not the backend: Rust
// (cmux-config dev_knobs.rs) owns the catalog, validation, presets and the plan, and the Swift
// provider runs the helper processes. This copy of the catalog keeps the same shape
// (`catalog_json()`), and the logic stays trivial: a preset replaces every value, a set stores it.
import type { DevKnob, DevKnobProblem, DevKnobProcess, DevKnobsCatalog, DevKnobsState, DevKnobValue } from "./types";

type K = Omit<DevKnob, "section" | "default"> & { default?: DevKnobValue };

const LOG_LEVELS = ["default", "info", "debug", "trace"];

function int(min: number, max: number, step: number, unit: string, fallback?: number) {
  return { kind: "int" as const, min, max, step, unit, default: fallback ?? (min > 0 ? min : 0) };
}

const SECTIONS: Array<[string, string, K[]]> = [
  [
    "load",
    "Load",
    [
      {
        key: "load.cpuThreads",
        title: "CPU Load Threads",
        help: "Spinning threads in a helper process (0: off).",
        ...int(0, 64, 1, "threads"),
        wired: "live",
        consumer: "process",
      },
      {
        key: "load.cpuDuty",
        title: "CPU Load Duty",
        help: "Share of each tick the load threads spin.",
        ...int(0, 100, 5, "%", 90),
        wired: "live",
        consumer: "process",
      },
      {
        key: "load.ramMb",
        title: "Memory Pressure",
        help: "Resident memory a helper process holds (0: off).",
        ...int(0, 32768, 256, "MB"),
        wired: "live",
        consumer: "process",
      },
      {
        key: "load.agents",
        title: "Fake Agents and Terminals",
        help: "cmux app perf sim: fake agent sessions, busy terminals and layout churn in workspaces it owns.",
        kind: "choice",
        choices: ["off", "baseline", "unreasonable"],
        wired: "live",
        consumer: "process",
      },
      {
        key: "load.agentScale",
        title: "Fake Agent Scale",
        help: "Multiplies the fake agents' workspaces, terminals and chats.",
        ...int(1, 20, 1, "x"),
        wired: "live",
        consumer: "process",
      },
      {
        key: "disk.writeLatencyMs",
        title: "Slow Disk",
        help: "Added to every sync of the agent daemon's store.",
        ...int(0, 5000, 50, "ms"),
        wired: "partial",
        consumer: "disk",
      },
      {
        key: "disk.fail",
        title: "Disk Full",
        help: "Every write of the agent daemon's store fails.",
        kind: "choice",
        choices: ["off", "enospc", "edquot"],
        wired: "partial",
        consumer: "disk",
      },
    ],
  ],
  [
    "network",
    "Network",
    [
      {
        key: "net.offline",
        title: "Offline",
        help: "The app's own requests fail as with no network.",
        kind: "toggle",
        wired: "partial",
        consumer: "app",
      },
      {
        key: "net.latencyMs",
        title: "Added Latency",
        help: "Added before each of the app's own requests.",
        ...int(0, 10000, 50, "ms"),
        wired: "partial",
        consumer: "app",
      },
      {
        key: "net.jitterMs",
        title: "Jitter",
        help: "Random extra latency, up to this much.",
        ...int(0, 5000, 50, "ms"),
        wired: "partial",
        consumer: "app",
      },
      {
        key: "net.lossPct",
        title: "Packet Loss",
        help: "Share of the app's own requests that fail as a dropped connection.",
        ...int(0, 100, 1, "%"),
        wired: "partial",
        consumer: "app",
      },
    ],
  ],
  [
    "daemon",
    "Daemon",
    [
      {
        key: "daemon.delayMs",
        title: "Slow Daemon",
        help: "Added before the terminal daemon answers each request.",
        ...int(0, 10000, 50, "ms"),
        wired: "live",
        consumer: "daemon",
      },
      {
        key: "daemon.failPct",
        title: "Failing Daemon",
        help: "Share of requests the daemon answers with an injected error.",
        ...int(0, 100, 1, "%"),
        wired: "live",
        consumer: "daemon",
      },
      {
        key: "daemon.stall",
        title: "Stalled Daemon",
        help: "The daemon never answers, so every request runs to its timeout.",
        kind: "toggle",
        wired: "live",
        consumer: "daemon",
      },
    ],
  ],
  [
    "render",
    "Rendering",
    [
      {
        key: "render.fpsOverlay",
        title: "Frame Time Overlay",
        help: "FPS and frame-time p50 and p95 over the window.",
        kind: "toggle",
        wired: "live",
        consumer: "app",
      },
      {
        key: "render.paintFlash",
        title: "Flash Redraws",
        help: "Briefly tints each view as it redraws.",
        kind: "toggle",
        wired: "partial",
        consumer: "app",
      },
    ],
  ],
  [
    "logging",
    "Logging",
    [
      {
        key: "log.app",
        title: "App Log",
        help: "The app's own log level.",
        kind: "choice",
        choices: LOG_LEVELS,
        wired: "partial",
        consumer: "app",
      },
      {
        key: "log.daemon",
        title: "Daemon Log",
        help: "The terminal daemon's log level.",
        kind: "choice",
        choices: LOG_LEVELS,
        wired: "live",
        consumer: "daemon",
      },
      {
        key: "log.network",
        title: "Network Log",
        help: "Each of the app's own requests, its time and its result.",
        kind: "choice",
        choices: LOG_LEVELS,
        wired: "partial",
        consumer: "app",
      },
      {
        key: "log.agents",
        title: "Agent Log",
        help: "Agent sessions and their daemon.",
        kind: "choice",
        choices: LOG_LEVELS,
        wired: "stub",
        consumer: "app",
      },
      {
        key: "log.render",
        title: "Render Log",
        help: "Frame budget overruns and slow layouts.",
        kind: "choice",
        choices: LOG_LEVELS,
        wired: "partial",
        consumer: "app",
      },
    ],
  ],
  [
    "flags",
    "Feature Flags",
    [
      {
        key: "flags.overrides",
        title: "Flag Overrides",
        help: "Feature flags forced on or off in this build only.",
        kind: "flags",
        wired: "stub",
        consumer: "app",
      },
    ],
  ],
  [
    "time",
    "Time",
    [
      {
        key: "time.offsetMinutes",
        title: "Clock Offset",
        help: "Moves the app's wall clock (relative times, schedules); monotonic time is untouched.",
        ...int(-43200, 43200, 15, "min"),
        wired: "stub",
        consumer: "app",
      },
    ],
  ],
  [
    "data",
    "Data",
    [
      {
        key: "data.profile",
        title: "Data Profile",
        help: "Relaunches on a named set of settings and state; default is the build's own.",
        kind: "name",
        wired: "partial",
        consumer: "relaunch",
      },
    ],
  ],
];

function defaultFor(knob: K): DevKnobValue {
  if (knob.default !== undefined) return knob.default;
  switch (knob.kind) {
    case "toggle":
      return false;
    case "int":
      return 0;
    case "choice":
      return knob.choices?.[0] ?? "";
    case "name":
      return "default";
    case "flags":
      return {};
  }
}

/** The catalog as `devKnobs.catalog` answers it (dev_knobs.rs `catalog_json`). */
export const SAMPLE_DEV_KNOBS_CATALOG: DevKnobsCatalog = {
  version: 1,
  sections: SECTIONS.map(([id, title, knobs]) => ({
    id,
    title,
    knobs: knobs.map((knob) => ({ ...knob, section: id, default: defaultFor(knob) })),
  })),
  presets: [
    { id: "off", title: "Off", summary: "Every knob back to no effect.", values: {} },
    {
      id: "high-load",
      title: "High Load",
      summary: "8 spinning threads, 4 GB held, unreasonable fake agents x2, slow disk, frame-time overlay.",
      values: {
        "load.cpuThreads": 8,
        "load.ramMb": 4096,
        "load.agents": "unreasonable",
        "load.agentScale": 2,
        "disk.writeLatencyMs": 250,
        "render.fpsOverlay": true,
        "log.render": "debug",
      },
    },
    {
      id: "offline",
      title: "Offline",
      summary: "The app's own requests fail as with no network.",
      values: { "net.offline": true, "log.network": "debug" },
    },
    {
      id: "flaky-network",
      title: "Flaky Network",
      summary: "800 ms latency, 400 ms jitter, 15% loss; the daemon answers late and fails 10%.",
      values: {
        "net.latencyMs": 800,
        "net.jitterMs": 400,
        "net.lossPct": 15,
        "daemon.delayMs": 300,
        "daemon.failPct": 10,
        "log.network": "debug",
      },
    },
    {
      id: "slow-daemon",
      title: "Slow Daemon",
      summary: "The terminal daemon answers after 2 s and fails a quarter of requests.",
      values: { "daemon.delayMs": 2000, "daemon.failPct": 25, "log.daemon": "debug" },
    },
  ],
};

function same(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || a === null || typeof b !== "object" || b === null) return false;
  if (Array.isArray(a) || Array.isArray(b)) {
    return (
      Array.isArray(a) && Array.isArray(b) && a.length === b.length && a.every((value, index) => same(value, b[index]))
    );
  }
  const aRecord = a as Record<string, unknown>;
  const bRecord = b as Record<string, unknown>;
  const aKeys = Object.keys(aRecord);
  const bKeys = Object.keys(bRecord);
  return (
    aKeys.length === bKeys.length &&
    aKeys.every((key) => Object.hasOwn(bRecord, key) && same(aRecord[key], bRecord[key]))
  );
}

export class MockDevKnobs {
  readonly changed = new Map<string, DevKnobValue>();
  problems: DevKnobProblem[] = [];
  notes: string[] = [];
  profile = "default";
  hudOpen = false;
  /** A process the mock says failed to start, by id. */
  processErrors: Record<string, string> = {};

  constructor(
    readonly catalog: DevKnobsCatalog = SAMPLE_DEV_KNOBS_CATALOG,
    preset?: string,
  ) {
    if (preset) this.applyPreset(preset);
  }

  private knob(key: string): DevKnob | undefined {
    for (const section of this.catalog.sections) {
      const knob = section.knobs.find((entry) => entry.key === key);
      if (knob) return knob;
    }
    return undefined;
  }

  /** Stores `value` (null: the default); throws a message for an unknown key. */
  set(key: string, value: DevKnobValue | null): void {
    const knob = this.knob(key);
    if (!knob) throw new Error(`no knob named ${key}`);
    if (value === null || same(value, knob.default)) this.changed.delete(key);
    else this.changed.set(key, value);
    this.problems = this.problems.filter((problem) => problem.key !== key);
  }

  applyPreset(id: string): void {
    const preset = this.catalog.presets.find((entry) => entry.id === id);
    if (!preset) throw new Error(`no preset named ${id}`);
    this.changed.clear();
    for (const [key, value] of Object.entries(preset.values)) this.set(key, value);
  }

  private preset(): string | null {
    const changed = Object.fromEntries([...this.changed.entries()].sort(([a], [b]) => a.localeCompare(b)));
    const match = this.catalog.presets.find((preset) => {
      const values = Object.fromEntries(Object.entries(preset.values).sort(([a], [b]) => a.localeCompare(b)));
      return same(values, changed);
    });
    return match?.id ?? null;
  }

  private value(key: string): DevKnobValue {
    return this.changed.get(key) ?? this.knob(key)?.default ?? false;
  }

  private processes(): DevKnobProcess[] {
    const out: DevKnobProcess[] = [];
    const cpu = Number(this.value("load.cpuThreads"));
    const ram = Number(this.value("load.ramMb"));
    const wants = {
      load: (cpu > 0 && Number(this.value("load.cpuDuty")) > 0) || ram > 0,
      agents: this.value("load.agents") !== "off",
    };
    for (const [id, pid] of [
      ["load", 48213],
      ["agents", 48214],
    ] as const) {
      const error = this.processErrors[id];
      if (error) out.push({ id, running: false, error });
      else if (wants[id]) out.push({ id, running: true, pid });
    }
    return out;
  }

  state(): DevKnobsState {
    const values: Record<string, DevKnobValue> = {};
    for (const section of this.catalog.sections)
      for (const knob of section.knobs) values[knob.key] = this.value(knob.key);
    return {
      catalog: this.catalog,
      read: {
        values,
        changed: Object.fromEntries(this.changed),
        preset: this.preset(),
        active: this.changed.size > 0,
        problems: this.problems,
      },
      processes: this.processes(),
      notes: this.notes,
      profile: this.profile,
      file:
        this.changed.size > 0 || this.problems.length > 0
          ? "~/Library/Application Support/com.cmuxterm.app.debug/dev-knobs.json"
          : null,
    };
  }
}
