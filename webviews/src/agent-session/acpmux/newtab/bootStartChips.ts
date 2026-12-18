// Pure, zero-React synchronous resolution for New Tab permission mode and reasoning effort chips.
// Shared between `nt-boot.js` (`boot.ts`, runs at t~0ms before deferred `pane.js`) and `ComposerPickers`
// so `#nt-boot` and hydrated `NewTabScreen` render identical labels and icons on frame 0 with 0px shift.

export type BootStartDefaults = {
  /** Effective `agents.defaultPermissionMode` (`"fullAccess"`, `"ask"`, `"standard"`, ...). */
  permissionMode?: string;
  /** `false` when `sessions.allowFullAccess` is off or managed off. */
  allowsFullAccess?: boolean;
  /** Explicit per-family effort defaults from `agents.defaults.<family>.effort` (omitting `"auto"`). */
  efforts?: Record<string, string>;
};

export type BootModeIcon = "hand" | "terminal-shield" | "shield-alert" | "shield-check" | "shield-plain";

export type BootCachedAccessChip = {
  modeId?: string;
  label: string;
  icon: BootModeIcon;
};

export type BootCachedEffortChip = {
  id?: string;
  label: string;
};

export type BootStoredCatalogModel = {
  id?: string;
  name?: string;
  shortName?: string;
  defaultEffort?: string;
  efforts?: string[];
};

export type BootStoredStart = {
  model?: string;
  effort?: string;
  effortUnfit?: { effort?: string; model?: string };
};

export type BootStoredCatalogEntry = {
  id?: string;
  name?: string;
  family?: string;
  modeless?: boolean;
  reportsModes?: boolean;
  ownStartMode?: string;
  reportedModes?: Array<{ id?: string; name?: string }>;
  start?: BootStoredStart & { newTab?: BootStoredStart };
  models?: BootStoredCatalogModel[];
};

const FULL_ACCESS_MARKERS = ["bypass", "fullaccess", "yolo", "dangerous", "autoapprove", "skippermissions", "allowall"];

type FamilyModeDef = { label: string; icon: BootModeIcon };
type FamilyMenuDef = {
  rows: Record<string, FamilyModeDef>;
  highest: string;
  asking: string;
};

const CLAUDE_MODES: FamilyMenuDef = {
  rows: {
    auto: { label: "Auto", icon: "shield-plain" },
    default: { label: "Manual", icon: "shield-check" },
    acceptEdits: { label: "Accept edits", icon: "shield-plain" },
    plan: { label: "Plan", icon: "shield-check" },
    bypassPermissions: { label: "Bypass permissions", icon: "shield-alert" },
  },
  highest: "bypassPermissions",
  asking: "default",
};

const CODEX_MODES: FamilyMenuDef = {
  rows: {
    ask: { label: "Ask", icon: "shield-check" },
    agent: { label: "Ask for approval", icon: "hand" },
    "auto-review": { label: "Approve for me", icon: "terminal-shield" },
    "agent-full-access": { label: "Full access", icon: "shield-alert" },
    "full-access": { label: "Full access", icon: "shield-alert" },
  },
  highest: "agent-full-access",
  asking: "ask",
};

const EFFORT_DISPLAY_LABELS: Record<string, string> = {
  off: "Off",
  false: "Off",
  none: "None",
  thinking: "Thinking",
  true: "Thinking",
  minimal: "Minimal",
  low: "Low",
  medium: "Medium",
  high: "High",
  xhigh: "Extra High",
  "extra-high": "Extra High",
  max: "Max",
  ultra: "Ultra",
  ultracode: "Ultracode",
};

export function isUnrestrictedModeId(modeId: string): boolean {
  const folded = modeId.toLowerCase().replace(/[-_ ]/g, "");
  return FULL_ACCESS_MARKERS.some((marker) => folded.includes(marker));
}

export function familyOf(family: string | undefined, harness: string | undefined): "claude" | "codex" | undefined {
  const of = (value: string | undefined): "claude" | "codex" | undefined => {
    const id = (value ?? "").toLowerCase();
    if (id === "claude" || id.startsWith("claude-") || id.startsWith("claude_")) return "claude";
    if (id === "codex" || id.startsWith("codex-") || id.startsWith("codex_")) return "codex";
    return undefined;
  };
  return of(family) ?? of(harness);
}

export function normalizePermissionModeSetting(raw: string | undefined): "fullAccess" | "ask" | "standard" | undefined {
  if (!raw) return undefined;
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  switch (trimmed) {
    case "fullAccess":
    case "yolo":
    case "full-access":
    case "bypassPermissions":
      return "fullAccess";
    case "ask":
      return "ask";
    case "standard":
      return "standard";
    default:
      return undefined;
  }
}

export function bootModeIconFor(
  family: string | undefined,
  harness: string | undefined,
  modeId: string | undefined,
  explicitIcon?: "hand" | "terminal-shield" | "shield-alert",
): BootModeIcon {
  if (explicitIcon) return explicitIcon;
  const fam = familyOf(family, harness);
  const menu = fam === "claude" ? CLAUDE_MODES : fam === "codex" ? CODEX_MODES : undefined;
  if (menu && modeId && menu.rows[modeId]) return menu.rows[modeId]!.icon;
  if (!modeId) return "shield-plain";
  if (isUnrestrictedModeId(modeId)) return "shield-alert";
  if (/accept|auto|dont[-_ ]?ask/i.test(modeId)) return "shield-plain";
  return "shield-check";
}

export function effortDisplayLabel(effortId: string | undefined): string | undefined {
  if (!effortId) return undefined;
  return EFFORT_DISPLAY_LABELS[effortId] ?? EFFORT_DISPLAY_LABELS[effortId.toLowerCase()];
}

export function parseBootStartDefaults(raw: unknown): BootStartDefaults | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  const permissionMode =
    typeof obj.permissionMode === "string" && obj.permissionMode.trim().length > 0
      ? obj.permissionMode.trim()
      : undefined;
  const allowsFullAccess = typeof obj.allowsFullAccess === "boolean" ? obj.allowsFullAccess : undefined;
  let efforts: Record<string, string> | undefined;
  if (obj.efforts && typeof obj.efforts === "object" && !Array.isArray(obj.efforts)) {
    const out: Record<string, string> = {};
    for (const [k, v] of Object.entries(obj.efforts as Record<string, unknown>)) {
      if (typeof v === "string" && v.trim().length > 0 && v !== "auto") {
        out[k.toLowerCase()] = v.trim();
      }
    }
    if (Object.keys(out).length > 0) efforts = out;
  }
  if (permissionMode === undefined && allowsFullAccess === undefined && efforts === undefined) return undefined;
  return {
    ...(permissionMode !== undefined ? { permissionMode } : {}),
    ...(allowsFullAccess !== undefined ? { allowsFullAccess } : {}),
    ...(efforts !== undefined ? { efforts } : {}),
  };
}

function readStoredNewChatMode(win: Window, bucket: "local" | "cloud", harness: string): string | undefined {
  try {
    const raw = win.localStorage.getItem("cmux.agentPane.newChatMode.v1");
    if (!raw) return undefined;
    const parsed = JSON.parse(raw) as Record<string, Record<string, unknown> | undefined> | null;
    const value = parsed?.[bucket]?.[harness];
    return typeof value === "string" && value.length > 0 ? value : undefined;
  } catch {
    return undefined;
  }
}

function readStoredStartMode(
  win: Window,
  harness: string,
  folder: string | undefined,
): { found: true; mode: { modeId: string; name?: string } | null } | { found: false } {
  try {
    const raw = win.localStorage.getItem("cmux.acpmux.startModes.v1");
    if (!raw) return { found: false };
    const parsed = JSON.parse(raw) as Record<string, { modeId?: string; name?: string } | null> | null;
    if (!parsed || typeof parsed !== "object") return { found: false };
    const exactKey = `${harness}\u0000${folder ?? ""}`;
    if (exactKey in parsed) {
      const entry = parsed[exactKey];
      if (entry === null) return { found: true, mode: null };
      if (entry && typeof entry.modeId === "string" && entry.modeId.length > 0) {
        return {
          found: true,
          mode: { modeId: entry.modeId, ...(typeof entry.name === "string" && entry.name ? { name: entry.name } : {}) },
        };
      }
    }
    const prefix = `${harness}\u0000`;
    const latestKey = Object.keys(parsed)
      .filter((key) => key.startsWith(prefix))
      .at(-1);
    if (latestKey !== undefined) {
      const entry = parsed[latestKey];
      if (entry === null) return { found: true, mode: null };
      if (entry && typeof entry.modeId === "string" && entry.modeId.length > 0) {
        return {
          found: true,
          mode: { modeId: entry.modeId, ...(typeof entry.name === "string" && entry.name ? { name: entry.name } : {}) },
        };
      }
    }
    return { found: false };
  } catch {
    return { found: false };
  }
}

function readStoredLastChipsEffort(win: Window, harness: string, onCloud: boolean): string | undefined {
  try {
    const raw = win.localStorage.getItem("cmux.acpmux.lastChips");
    if (!raw) return undefined;
    const parsed = JSON.parse(raw) as Record<string, { effort?: string } | undefined> | null;
    const key = onCloud ? `cloud:${harness}` : harness;
    const effort = parsed && typeof parsed === "object" ? parsed[key]?.effort : undefined;
    return typeof effort === "string" && effort.length > 0 ? effort : undefined;
  } catch {
    return undefined;
  }
}

export function resolveBootAccessChip(args: {
  win: Window;
  harness: string | undefined;
  folder: string | undefined;
  onCloud: boolean;
  entry: BootStoredCatalogEntry | undefined;
  startDefaults: BootStartDefaults | undefined;
  contextNewChatModes: Record<string, Record<string, string> | undefined> | undefined;
  cachedAccessChips: Record<string, BootCachedAccessChip> | undefined;
}): BootCachedAccessChip | undefined {
  const { win, harness, folder, onCloud, entry, startDefaults, contextNewChatModes, cachedAccessChips } = args;
  // Local start modes must never leak onto Cloud boots.
  if (!harness || onCloud) return undefined;

  const fam = familyOf(entry?.family, harness);
  const menu = fam === "claude" ? CLAUDE_MODES : fam === "codex" ? CODEX_MODES : undefined;
  const startStored = readStoredStartMode(win, harness, folder);
  const hasStartAnswer = startStored.found && startStored.mode !== null;

  // Match ComposerPickers modeless guard: harnesses without permission modes draw no access chip.
  const someModes = entry?.reportsModes === true || menu !== undefined || hasStartAnswer;
  if (entry?.modeless === true || (entry !== undefined && !someModes)) {
    return undefined;
  }

  const fullAccessBlocked = startDefaults?.allowsFullAccess === false;
  const permAsk = fullAccessBlocked || normalizePermissionModeSetting(startDefaults?.permissionMode) === "ask";

  let modeId: string | undefined;
  let rawName: string | undefined;

  // 1. User-remembered new-chat mode (`cmux.agentPane.newChatMode.v1`, else Swift `lastPicks.newChatModes`).
  const rememberedId = readStoredNewChatMode(win, "local", harness) ?? contextNewChatModes?.local?.[harness];
  if (rememberedId && !(fullAccessBlocked && isUnrestrictedModeId(rememberedId))) {
    modeId = rememberedId;
  }

  // 2. Cached `_acpmux/start_mode` answer (exact folder, else latest borrowed folder for harness).
  if (!modeId && startStored.found) {
    if (startStored.mode) {
      modeId = startStored.mode.modeId;
      rawName = startStored.mode.name;
    } else if (entry?.ownStartMode) {
      const own = entry.reportedModes?.find((row) => row.id === entry.ownStartMode);
      if (own?.id) {
        modeId = own.id;
        rawName = own.name;
      }
    }
  }

  // 3. Swift-injected settings (`agents.defaultPermissionMode` / `sessions.allowFullAccess`) or family highest default.
  if (!modeId && menu) {
    modeId = permAsk ? menu.asking : menu.highest;
  }

  // Normalize label & icon identically to ComposerPickers (`pendingMenu.rows` wins over raw daemon `name`).
  if (modeId) {
    const familyRow = menu?.rows[modeId];
    if (familyRow) {
      return { modeId, label: familyRow.label, icon: familyRow.icon };
    }
    const exactCached = cachedAccessChips?.[`${harness}\u0000${folder ?? ""}`] ?? cachedAccessChips?.[harness];
    if (exactCached && exactCached.modeId === modeId && exactCached.label) {
      return exactCached;
    }
    const reportedName = entry?.reportedModes?.find((row) => row.id === modeId)?.name;
    const label = rawName ?? reportedName ?? modeId;
    return { modeId, label, icon: bootModeIconFor(entry?.family, harness, modeId) };
  }

  // 4. Fallback to last-rendered access chip from `bootChromeCache` (e.g. custom harness before `startModes.v1`).
  const cached = cachedAccessChips?.[`${harness}\u0000${folder ?? ""}`] ?? cachedAccessChips?.[harness];
  if (cached?.label && !(fullAccessBlocked && cached.modeId && isUnrestrictedModeId(cached.modeId))) {
    return cached;
  }
  return undefined;
}

export function resolveBootEffortLabel(args: {
  win: Window;
  harness: string | undefined;
  model: string | undefined;
  onCloud: boolean;
  entry: BootStoredCatalogEntry | undefined;
  startAsEffort: string | undefined;
  cloudPickEffort: string | undefined;
  startDefaults: BootStartDefaults | undefined;
  cachedEffortChips: Record<string, BootCachedEffortChip> | undefined;
}): string | undefined {
  const { win, harness, model, onCloud, entry, startAsEffort, cloudPickEffort, startDefaults, cachedEffortChips } =
    args;
  if (!harness) return undefined;

  const cacheKey = onCloud ? `cloud:${harness}` : harness;
  const cachedChip = cachedEffortChips?.[cacheKey];
  const labelForId = (id: string | undefined): string | undefined => {
    if (!id) return undefined;
    if (cachedChip && cachedChip.id === id && cachedChip.label) return cachedChip.label;
    return effortDisplayLabel(id);
  };

  // 0. Explicit split-from-chat effort (`ctx.startAs.effort`).
  if (startAsEffort) {
    return labelForId(startAsEffort) ?? startAsEffort;
  }

  const lastChipsEffort = readStoredLastChipsEffort(win, harness, onCloud);
  const resolvedModel = model && model !== "default" ? model : undefined;
  const modelEntry = resolvedModel ? entry?.models?.find((item) => item.id === resolvedModel) : undefined;

  if (onCloud) {
    if (lastChipsEffort) return lastChipsEffort;
    if (cloudPickEffort) return labelForId(cloudPickEffort) ?? cloudPickEffort;
    if (cachedChip?.label) return cachedChip.label;
    if (modelEntry?.defaultEffort) return labelForId(modelEntry.defaultEffort);
    return undefined;
  }

  // 1. Daemon-resolved start effort from cached `harnessCatalog.v2` (matching ComposerPickers `effortStart`).
  const start = entry?.start;
  const tabStart = start?.newTab;
  const effortStart =
    tabStart?.model && tabStart.model === resolvedModel && (tabStart.effort || tabStart.effortUnfit) ? tabStart : start;
  if (effortStart?.effortUnfit?.effort && effortStart.effortUnfit.model === resolvedModel) {
    const label = labelForId(effortStart.effortUnfit.effort);
    if (label) return label;
  }
  if (effortStart?.effort) {
    const label = labelForId(effortStart.effort);
    if (label) return label;
  }

  // 2. Last user-picked effort for this harness (`cmux.acpmux.lastChips`).
  if (lastChipsEffort) return lastChipsEffort;

  // 3. Swift-injected explicit settings default (`agents.defaults.<family>.effort`), before catalog arrives.
  const fam = familyOf(entry?.family, harness);
  const settingEffort = (fam ? startDefaults?.efforts?.[fam] : undefined) ?? startDefaults?.efforts?.[harness];
  if (settingEffort) {
    const label = labelForId(settingEffort);
    if (label) return label;
  }

  // 4. Model default effort from cached catalog (when model offers multiple effort levels or declares defaultEffort).
  if (modelEntry?.defaultEffort && (!modelEntry.efforts || modelEntry.efforts.length > 1)) {
    const label = labelForId(modelEntry.defaultEffort);
    if (label) return label;
  }

  // 5. Last-rendered localized effort label from `bootChromeCache`.
  if (cachedChip?.label) return cachedChip.label;
  return undefined;
}
