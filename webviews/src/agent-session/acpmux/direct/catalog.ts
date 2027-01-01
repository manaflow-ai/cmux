import { isPickerHarness } from "../routerKinds";
import type { AcpmuxSnapshot, StartSource } from "../model";
import { agentName } from "../agents";
import { parseHarnessIconSpec, rememberHarnessIcons } from "../../shared/harnessIcons";
import { reportsModes, reportsNoModes } from "../permissionModes";
import { harnessRefusal } from "./refusals";

const FOLDER_STATE_SET: ReadonlySet<string> = new Set(["enabled", "needs-enable", "needs-trust", "error"]);
const MODEL_BOOL_KEYS = ["curated", "declared"] as const;
const MODEL_STR_KEYS = ["shortName", "family", "defaultEffort"] as const;

type CatalogEntry = AcpmuxSnapshot["catalog"][number];
type CatalogModel = CatalogEntry["models"][number];
type CatalogStart = NonNullable<CatalogEntry["start"]>;

function mapCatalogModels(rawModels: unknown): CatalogModel[] {
  if (!Array.isArray(rawModels) || rawModels.length === 0) return [];
  const models: CatalogModel[] = [];
  for (let i = 0; i < rawModels.length; i += 1) models.push(catalogModel(rawModels[i]));
  return models;
}

/// The folder profiles of a `_acpmux/harnesses {cwd}` reply (`folderProfiles`) as catalog entries.
/// An entry without an id, a folder or a known state is dropped.
export function normalizeFolderProfiles(value: any): AcpmuxSnapshot["catalog"] {
  const profiles: any[] = Array.isArray(value?.folderProfiles) ? value.folderProfiles : [];
  const out: AcpmuxSnapshot["catalog"] = [];
  for (let i = 0; i < profiles.length; i += 1) {
    const profile = profiles[i];
    const id = typeof profile?.id === "string" ? profile.id : "";
    const folder = typeof profile?.folder === "string" ? profile.folder : "";
    const state = typeof profile?.state === "string" && FOLDER_STATE_SET.has(profile.state) ? profile.state : undefined;
    if (!id || !folder || !state) continue;
    const first = Array.isArray(profile.diagnostics) ? profile.diagnostics[0] : undefined;
    const diagnostic =
      typeof first === "string" ? first : typeof first?.message === "string" ? first.message : undefined;
    const folderInfo: NonNullable<CatalogEntry["folder"]> = {
      folder,
      state: state as "enabled" | "needs-enable" | "needs-trust" | "error",
    };
    if (typeof profile.path === "string") folderInfo.path = profile.path;
    if (diagnostic) folderInfo.diagnostic = diagnostic;
    const entry: CatalogEntry = {
      id,
      name: typeof profile.displayName === "string" && profile.displayName ? profile.displayName : id,
      models: mapCatalogModels(profile.models),
      folder: folderInfo,
    };
    if (typeof profile.family === "string" && profile.family) entry.family = profile.family;
    if (typeof profile.icon === "string" && profile.icon) entry.icon = profile.icon;
    out.push(entry);
  }
  return out;
}

/// One `_acpmux/models` entry: id and name, plus the metadata a declared profile model carries.
export function catalogModel(model: any): CatalogModel {
  const entry: CatalogModel = {
    id: String(model?.id ?? model?.modelId),
    name: typeof model?.name === "string" ? model.name : undefined,
  };
  if (typeof model?.unavailable === "string") entry.unavailable = model.unavailable;
  if (entry.unavailable && typeof model?.codexUpdateVersion === "string")
    entry.codexUpdateVersion = model.codexUpdateVersion;
  for (let i = 0; i < MODEL_BOOL_KEYS.length; i += 1) {
    const key = MODEL_BOOL_KEYS[i]!;
    if (typeof model?.[key] === "boolean") entry[key] = model[key];
  }
  for (let i = 0; i < MODEL_STR_KEYS.length; i += 1) {
    const key = MODEL_STR_KEYS[i]!;
    if (typeof model?.[key] === "string" && model[key]) entry[key] = model[key];
  }
  if (Array.isArray(model?.efforts)) {
    const efforts: string[] = [];
    for (let i = 0; i < model.efforts.length; i += 1) {
      const val = model.efforts[i];
      if (typeof val === "string") efforts.push(val);
    }
    entry.efforts = efforts;
  }
  if (typeof model?.fast === "boolean") entry.fast = model.fast;
  if (model?.isDefault === true) entry.isDefault = true;
  if (Array.isArray(model?.serviceTiers)) {
    const tiers: NonNullable<CatalogModel["serviceTiers"]> = [];
    for (let i = 0; i < model.serviceTiers.length; i += 1) {
      const tier = model.serviceTiers[i];
      if (typeof tier === "string" && tier.trim()) {
        tiers.push(tier);
      } else if (typeof tier?.id === "string" && tier.id.trim()) {
        const tierObj: { id: string; name?: string; description?: string } = { id: tier.id };
        if (typeof tier.name === "string") tierObj.name = tier.name;
        if (typeof tier.description === "string") tierObj.description = tier.description;
        tiers.push(tierObj);
      }
    }
    entry.serviceTiers = tiers;
  }
  if (Number.isInteger(model?.contextWindow) && model.contextWindow > 0) entry.contextWindow = model.contextWindow;
  return entry;
}

/// A harness map's entries in acpmux's order: its default (`defaultHarness`) first, then by id. The
/// native relay re-encodes the reply, so the map's own key order means nothing (a first launch
/// asked the model router instead of Claude Code).
function harnessEntries(harnesses: Record<string, unknown>, preferred: unknown): any[] {
  const ids = Object.keys(harnesses).sort((a, b) =>
    a === preferred ? -1 : b === preferred ? 1 : a < b ? -1 : a > b ? 1 : 0,
  );
  const out: any[] = [];
  for (let i = 0; i < ids.length; i += 1) {
    const id = ids[i]!;
    out.push({ id, ...(harnesses[id] as any) });
  }
  return out;
}

function parseStartSource(raw: unknown): StartSource | undefined {
  return raw === "saved" || raw === "profile" || raw === "harness" || raw === "catalog" ? raw : undefined;
}

/// `_acpmux/harnesses` `start` ({model?, effort?, modelSource?, effortSource?}), with only its
/// known fields.
function harnessStart(value: unknown): CatalogEntry["start"] {
  if (!value || typeof value !== "object") return undefined;
  const { model, effort, modelSource, effortSource, newTab, effortUnfit } = value as Record<string, unknown>;
  const hasModel = typeof model === "string" && model.length > 0;
  const hasEffort = typeof effort === "string" && effort.length > 0;
  if (!hasModel && !hasEffort) return undefined;
  const start: CatalogStart = {};
  if (newTab && typeof newTab === "object") {
    const own = newTab as Record<string, unknown>;
    const nextNewTab: NonNullable<CatalogStart["newTab"]> = {};
    if (typeof own.model === "string" && own.model) nextNewTab.model = own.model;
    if (typeof own.effort === "string" && own.effort) nextNewTab.effort = own.effort;
    const ownUnfit = unfitEffort(own.effortUnfit);
    if (ownUnfit) nextNewTab.effortUnfit = ownUnfit;
    const ownSource = parseStartSource(own.modelSource);
    if (ownSource) nextNewTab.modelSource = ownSource;
    start.newTab = nextNewTab;
  }
  if (hasModel) start.model = model as string;
  if (hasEffort) start.effort = effort as string;
  const mSource = parseStartSource(modelSource);
  if (mSource) start.modelSource = mSource;
  const eSource = parseStartSource(effortSource);
  if (eSource) start.effortSource = eSource;
  const topUnfit = unfitEffort(effortUnfit);
  if (topUnfit) start.effortUnfit = topUnfit;
  return start;
}

/// acpmux's `effortUnfit`: the person's level the start model does not offer (start_defaults.rs).
function unfitEffort(raw: unknown): { effort: string; model: string } | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const { effort, model } = raw as Record<string, unknown>;
  return typeof effort === "string" && effort && typeof model === "string" && model ? { effort, model } : undefined;
}

export function normalizeCatalog(value: any): AcpmuxSnapshot["catalog"] {
  const harnesses = value?.harnesses ?? value?.items ?? value ?? [];
  const entries: any[] = Array.isArray(harnesses) ? harnesses : harnessEntries(harnesses, value?.defaultHarness);
  // acpmux's harness map named none of them its default (a Mac with only the built-in Chief and
  // UniiChat, default_harness.rs): New Tab then starts on no agent and offers Add harness.
  const preferred = value?.defaultHarness;
  let hasPreferred = false;
  if (typeof preferred === "string") {
    for (let i = 0; i < entries.length; i += 1) {
      if (entries[i]?.id === preferred) {
        hasPreferred = true;
        break;
      }
    }
  }
  const noDefault = !Array.isArray(harnesses) && harnesses !== value && entries.length > 0 && !hasPreferred;
  const catalog: AcpmuxSnapshot["catalog"] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = catalogEntry(entries[i]);
    if (noDefault) entry.noDefault = true;
    catalog.push(entry);
  }
  // Every AgentMark given a harness id draws its icon (shared/harnessIcons.ts).
  rememberHarnessIcons(catalog);
  return catalog;
}

function catalogEntry(harness: any): CatalogEntry {
  const id = String(harness.id ?? harness.name);
  const iconSpec = parseHarnessIconSpec(harness.iconSpec);
  const start = harnessStart(harness.start);
  const hasReportedModes = reportsModes(harness.reported);
  const refusal = harnessRefusal(harness);
  const login = typeof harness.auth?.login === "string" ? harness.auth.login.trim() : "";
  const entry: CatalogEntry = {
    id,
    name: agentName(
      id,
      typeof harness.displayName === "string" && harness.displayName
        ? harness.displayName
        : harness.name == null
          ? undefined
          : String(harness.name),
    ),
    models: mapCatalogModels(harness.models),
  };
  if (typeof harness.kind === "string") entry.kind = harness.kind;
  if (typeof harness.family === "string" && harness.family) entry.family = harness.family;
  if (typeof harness.icon === "string" && harness.icon) entry.icon = harness.icon;
  if (iconSpec) entry.iconSpec = iconSpec;
  // Terminals and model routers are not chat harness choices. A real launcher can still have
  // a cmux-prefixed ID: only the declared kind determines whether it belongs in the picker.
  // acpmux's `pickerHidden`: the cmux model router profile, Claude's automatic fallback.
  if (!isPickerHarness(harness)) entry.pickable = false;
  if (start) entry.start = start;
  // Its chats report no permission modes (`reported`): a new chat on it draws no Mode chip.
  if (reportsNoModes(harness.reported)) entry.modeless = true;
  // Its chats (or its startup probe) report permission modes: a new chat holds its Mode chip.
  if (hasReportedModes) {
    entry.reportsModes = true;
    assignReportedModes(entry, harness.reported);
  }
  if (login) entry.auth = { login };
  // Why acpmux will not start it, when it says: its launcher check (`unavailable`), else its
  // failed model probe (`probeError`).
  if (refusal) entry.unavailable = refusal;
  if (!harness.unavailable && refusal) entry.probeFailed = true;
  if (harness.probeChecking === true && !refusal && harness.probeSignIn !== true) entry.checking = true;
  if (harness.probeErrorConfirmed === true && refusal) entry.refusalConfirmed = true;
  // acpmux read its probe's refusal as the agent's own sign-in (`probeSignIn`); a launcher's
  // refusal (`unavailable`) is never one.
  if (!harness.unavailable && harness.probeSignIn === true) entry.signInRefusal = true;
  return entry;
}

/// A harness row's reported modes as a new chat's Mode menu rows, and the mode the harness starts a
/// chat in when acpmux sets none (`reported.startModeId`) when it is one of them.
function assignReportedModes(target: CatalogEntry, reported: any): void {
  const rows: NonNullable<CatalogEntry["reportedModes"]> = [];
  const own = typeof reported?.startModeId === "string" ? reported.startModeId : undefined;
  let hasOwn = false;
  if (Array.isArray(reported?.modes)) {
    for (let i = 0; i < reported.modes.length; i += 1) {
      const mode = reported.modes[i];
      if (typeof mode?.id !== "string" || !mode.id) continue;
      if (mode.id === own) hasOwn = true;
      const entry: { id: string; name?: string; description?: string } = { id: mode.id };
      if (typeof mode.name === "string" && mode.name) entry.name = mode.name;
      if (typeof mode.description === "string" && mode.description) entry.description = mode.description;
      rows.push(entry);
    }
  }
  if (rows.length > 0) target.reportedModes = rows;
  if (own && hasOwn) target.ownStartMode = own;
}
