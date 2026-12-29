// The Chief editor's calls (ChiefPage.tsx), the same in Home and in Settings: what the person
// changes goes to the Chief owner through the host's page relay (`cmux.chief.profile.*`, the
// person's gesture for create, undo and the gesture fields: personality, instructions, the grant,
// the backend, `locked`), and the backends through the host's harness center
// (`cmux.chief.backend.*`: acpmux's list, add, doctor). A bring-your-own key goes to the host in
// the one add call and to the Keychain from there; the page keeps no copy.
import { isDefaultChoice } from "../../agent-session/acpmux/defaultChoice";
import {
  EFFORT_ORDER,
  EMPTY_MODEL_CATALOG,
  getBundledCatalogFallback,
  type ModelCatalog,
} from "../../agent-session/acpmux/modelCatalogData";
import { lazyChunk } from "../../lazyChunk";
import { isPickerHarness } from "../../agent-session/acpmux/routerKinds";
import { parseHarnessIconSpec, rememberHarnessIcons } from "../../agent-session/shared/harnessIcons";
import type { PageClient } from "../shared/pageClient";
import { userMessage } from "../shared/userMessage";
import { chiefBackendDisplayName, chiefShortModelName } from "./chiefNames";
import { chief as chiefRecord } from "./daemonPeople";
import type {
  HomeChief,
  HomeChiefBackend,
  HomeChiefByoBackend,
  HomeChiefDoctor,
  HomeChiefEngine,
  HomeChiefGrantChange,
  HomeChiefProfile,
  HomeChiefRevision,
} from "./types";

/** What one Save sends: the profile, and only the grant, backend and lock fields that changed. */
export interface ChiefSave {
  profile: HomeChiefProfile;
  grant?: HomeChiefGrantChange;
  engine?: Partial<HomeChiefEngine>;
  locked?: boolean;
  /** A picture to set, null to clear it, undefined for no change. */
  picture: { mediaType: string; data: string } | null | undefined;
}

/** The editor's data source: Home's sheets (HomeSheets) or Settings' Chiefs card. */
export interface ChiefEditorService {
  /** The host relays the person's gesture (create, undo, the gesture fields). */
  readonly grants: boolean;
  /** Makes a Chief; resolves true when it was made. */
  create(save: ChiefSave): Promise<boolean>;
  /** Saves a Chief; resolves true when every part was saved. */
  update(before: HomeChief, save: ChiefSave): Promise<boolean>;
  /** Leaves the editor. */
  close(): void;
  /** The Chief's revisions, newest first. */
  history(chief: string): Promise<HomeChiefRevision[]>;
  /** Makes the record equal to `toRev` (default: the revision before the current one). */
  undo(chief: HomeChief, toRev?: number): Promise<HomeChief | undefined>;
  /** The installed acpmux harnesses with their models. */
  backends(): Promise<HomeChiefBackend[]>;
  /** Every harness id acpmux has, any source and any kind (terminal ones too): a new id goes past these. */
  harnessIds(): Promise<string[]>;
  /** Adds a backend (the key goes to the Keychain through the host); resolves its harness id. */
  addBackend(backend: HomeChiefByoBackend): Promise<string>;
  /** A real hello turn on the harness (`doctor {id, prompt: true}`); `chief` (the Chief being
   * edited) checks an open-source brain from that Chief's own brain home, as its turns run it. */
  checkBackend(id: string, chief?: string): Promise<HomeChiefDoctor>;
  /** Removes a backend this editor added whose check never passed (the form closed or started
   * over). Only where the host serves it: Settings' `cmux.settings.agents.run`; Home has none. */
  removeBackend?(id: string): Promise<void>;
}

const SELECTORS = { machine: "current", session: "current" };

/** The plain sentence of a failure; the owner's own text stays in the error. */
export const describeError = (error: unknown) => userMessage(error);

/** The record fields of a Save that need the person's gesture (sent through the host). */
export function gestureFields(before: HomeChief | undefined, save: ChiefSave): Record<string, unknown> {
  const fields: Record<string, unknown> = {};
  if (!before || save.profile.personality !== before.personality) fields.personality = save.profile.personality;
  if (!before || save.profile.instructions !== before.instructions) fields.instructions = save.profile.instructions;
  if (save.grant?.tools) fields.tools = [...save.grant.tools].sort();
  if (save.grant?.harnesses) fields.harnesses = [...save.grant.harnesses].sort();
  if (save.engine) {
    for (const key in save.engine) {
      if (Object.hasOwn(save.engine, key)) {
        fields[key] = save.engine[key as keyof typeof save.engine] ?? "";
      }
    }
  }
  if (save.locked !== undefined) fields.locked = save.locked;
  return fields;
}

const ENGINE_KEYS = ["harness", "model", "effort"] as const;
const HUMAN_ACTORS = new Set(["", "owner", "user", "person", "terminal", "page"]);

/** Switching harnesses clears omitted options. Keep explicit selections even if both providers offer them. */
export function engineChange(before: HomeChief | undefined, engine: HomeChiefEngine): Partial<HomeChiefEngine> {
  const change: Partial<HomeChiefEngine> = {};
  const switched = (before?.engine?.harness ?? "") !== engine.harness;
  for (let i = 0; i < ENGINE_KEYS.length; i += 1) {
    const key = ENGINE_KEYS[i]!;
    if ((before?.engine?.[key] ?? "") !== engine[key] || (switched && engine[key])) change[key] = engine[key];
  }
  return change;
}

/** The record fields one revision changed against the one before it (oldest has none). */
export const REVISION_FIELDS = [
  "name",
  "role",
  "avatar",
  "personality",
  "instructions",
  "tools",
  "harnesses",
  "engine",
  "selfEdit",
  "locked",
] as const;
export type RevisionField = (typeof REVISION_FIELDS)[number];

function sameEngine(a: HomeChief["engine"], b: HomeChief["engine"]): boolean {
  if (a === b) return true;
  const ah = a?.harness ?? "";
  const am = a?.model ?? "";
  const ae = a?.effort ?? "";
  const bh = b?.harness ?? "";
  const bm = b?.model ?? "";
  const be = b?.effort ?? "";
  if (ah === bh && am === bm && ae === be) return true;
  if (!ah.includes("/") && !bh.includes("/") && !ae.includes("/") && !be.includes("/")) return false;
  return `${ah}/${am}/${ae}` === `${bh}/${bm}/${be}`;
}

function sameSortedList(a: readonly string[], b: readonly string[]): boolean {
  if (a === b) return true;
  const alen = a.length;
  const blen = b.length;
  if (alen === blen) {
    let same = true;
    for (let i = 0; i < alen; i += 1) {
      if (a[i] !== b[i]) {
        same = false;
        break;
      }
    }
    if (same) return true;
    if (alen <= 1) return false;
    const sa = [...a].sort();
    const sb = [...b].sort();
    let hasComma = false;
    let sortedSame = true;
    for (let i = 0; i < alen; i += 1) {
      const av = sa[i]!;
      const bv = sb[i]!;
      if (av !== bv) sortedSame = false;
      if (!hasComma && (av.includes(",") || bv.includes(","))) hasComma = true;
    }
    if (sortedSame) return true;
    return hasComma ? sa.join() === sb.join() : false;
  }
  if (alen === 0) return blen === 1 && b[0] === "";
  if (blen === 0) return alen === 1 && a[0] === "";
  for (let i = 0; i < alen; i += 1) {
    if (a[i]!.includes(",")) return [...a].sort().join() === [...b].sort().join();
  }
  for (let i = 0; i < blen; i += 1) {
    if (b[i]!.includes(",")) return [...a].sort().join() === [...b].sort().join();
  }
  return false;
}

export function revisionChanges(revision: HomeChief, previous: HomeChief | undefined): RevisionField[] {
  if (!previous) return [];
  const changed: RevisionField[] = [];
  if ((revision.name ?? "") !== (previous.name ?? "")) changed.push("name");
  if ((revision.role ?? "") !== (previous.role ?? "")) changed.push("role");
  if ((revision.avatar ?? "") !== (previous.avatar ?? "")) changed.push("avatar");
  if ((revision.personality ?? "") !== (previous.personality ?? "")) changed.push("personality");
  if ((revision.instructions ?? "") !== (previous.instructions ?? "")) changed.push("instructions");
  if (!sameSortedList(revision.tools, previous.tools)) changed.push("tools");
  if (!sameSortedList(revision.harnesses, previous.harnesses)) changed.push("harnesses");
  if (!sameEngine(revision.engine, previous.engine)) changed.push("engine");
  if (!sameSortedList(revision.selfEdit, previous.selfEdit)) changed.push("selfEdit");
  if ((revision.locked === true) !== (previous.locked === true)) changed.push("locked");
  return changed;
}

/** A `chief.profile.history` answer as revisions, newest first. */
export function parseHistory(answer: unknown): HomeChiefRevision[] {
  const list = (answer as { revisions?: unknown } | undefined)?.revisions;
  if (!Array.isArray(list)) return [];
  const out: HomeChiefRevision[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const item = list[i];
    if (typeof item !== "object" || item === null) continue;
    const raw = item as Record<string, unknown>;
    out.push({
      rev: Number(raw.rev) || 0,
      at: typeof raw.at === "string" ? raw.at : "",
      actor: actorId(raw.actor),
      operation: typeof raw.operation === "string" ? raw.operation : "",
      record: chiefRecord((raw.record ?? {}) as Record<string, unknown>),
    });
  }
  if (out.length > 1) out.sort((a, b) => b.rev - a.rev);
  return out;
}

/** A revision's actor: a Chief's id when a Chief made it, else empty (the person). */
function actorId(actor: unknown): string {
  if (typeof actor === "string") return HUMAN_ACTORS.has(actor) ? "" : actor;
  if (actor && typeof actor === "object") {
    const fields = actor as Record<string, unknown>;
    const id = fields.chief ?? fields.agent ?? (fields.kind === "chief" ? fields.id : undefined);
    return typeof id === "string" ? id : "";
  }
  return "";
}

/** Internal / transport-variant harnesses that should never be offered as Chief backends. */
const HIDDEN_CHIEF_BACKENDS = new Set(["chief", "cloud-v2", "cmux", "codex-acp", "codex-app-server", "opencode-v2"]);

function buildEffortRank(): ReadonlyMap<string, number> {
  const map = new Map<string, number>();
  for (let i = 0; i < EFFORT_ORDER.length; i += 1) map.set(EFFORT_ORDER[i]!, i);
  return map;
}

const EFFORT_RANK = buildEffortRank();

function sortEfforts(efforts: readonly string[]): string[] {
  const len = efforts.length;
  if (len === 0) return [];
  if (len === 1) return efforts[0] ? [efforts[0]!] : [];
  const seen = new Set<string>();
  const unique: string[] = [];
  for (let i = 0; i < len; i += 1) {
    const effort = efforts[i]!;
    if (!effort || seen.has(effort)) continue;
    seen.add(effort);
    unique.push(effort);
  }
  if (unique.length > 1) {
    unique.sort((a, b) => {
      const ai = EFFORT_RANK.get(a);
      const bi = EFFORT_RANK.get(b);
      if (ai !== undefined && bi !== undefined) return ai - bi;
      if (ai !== undefined) return -1;
      if (bi !== undefined) return 1;
      return a.localeCompare(b);
    });
  }
  return unique;
}

let bundledCatalogPromise: Promise<ModelCatalog> | undefined;

const loadBundledCatalog = lazyChunk((): Promise<ModelCatalog> => {
  const existing = getBundledCatalogFallback();
  if (existing) return Promise.resolve(existing);
  bundledCatalogPromise ??= import("../../agent-session/acpmux/bundledModelCatalog").then(
    (module) => module.BUNDLED_MODEL_CATALOG,
    (error: unknown) => {
      bundledCatalogPromise = undefined;
      throw error;
    },
  );
  return bundledCatalogPromise;
});

type CatalogHarnessEntry = ModelCatalog["harnesses"][number];
type CatalogModelEntry = CatalogHarnessEntry["models"][number];
type IndexedHarnessCatalog = {
  harness: CatalogHarnessEntry;
  activeModels: CatalogModelEntry[];
  byId: Map<string, CatalogModelEntry>;
};

const catalogIndexCache = new WeakMap<ModelCatalog, Map<string, IndexedHarnessCatalog>>();

function getCatalogIndex(catalog: ModelCatalog): Map<string, IndexedHarnessCatalog> {
  let index = catalogIndexCache.get(catalog);
  if (index) return index;
  index = new Map<string, IndexedHarnessCatalog>();
  const harnesses = catalog.harnesses;
  for (let i = 0; i < harnesses.length; i += 1) {
    const harness = harnesses[i]!;
    const activeModels: CatalogModelEntry[] = [];
    const byId = new Map<string, CatalogModelEntry>();
    for (let j = 0; j < harness.models.length; j += 1) {
      const m = harness.models[j]!;
      if (m.status === "deprecated" || m.status === "disabled") continue;
      activeModels.push(m);
      byId.set(m.id, m);
    }
    const indexed: IndexedHarnessCatalog = { harness, activeModels, byId };
    if (!index.has(harness.id)) index.set(harness.id, indexed);
    for (let f = 0; f < harness.families.length; f += 1) {
      const family = harness.families[f]!;
      if (!index.has(family)) index.set(family, indexed);
    }
  }
  catalogIndexCache.set(catalog, index);
  return index;
}

function parseRawModels(rawList: readonly unknown[]): HomeChiefBackend["models"] {
  const out: HomeChiefBackend["models"] = [];
  for (let i = 0; i < rawList.length; i += 1) {
    const m = model(rawList[i]);
    if (m.id && !isDefaultChoice(m)) out.push(m);
  }
  return out;
}

/** `cmux.chief.backend.list` (`{harnesses: _acpmux/harnesses, models: _acpmux/models}`) as the
 * picker's rows: real user-facing chat harnesses (its default first, then by name), enriched with
 * bundled catalog display names, models, and per-model effort levels. */
export function parseBackends(
  answer: unknown,
  bundledCatalog: ModelCatalog = getBundledCatalogFallback() ?? EMPTY_MODEL_CATALOG,
): HomeChiefBackend[] {
  const { map, listed } = listedHarnesses(answer);
  const fields = (answer ?? {}) as { harnesses?: unknown; models?: unknown };
  const probedRaw = new Map<string, readonly unknown[]>();
  const probed = (fields.models as { harnesses?: unknown } | undefined)?.harnesses;
  if (Array.isArray(probed)) {
    for (let i = 0; i < probed.length; i += 1) {
      const entry = probed[i] as Record<string, unknown>;
      if (typeof entry.harness !== "string" || !Array.isArray(entry.models)) continue;
      probedRaw.set(entry.harness, entry.models as readonly unknown[]);
    }
  }
  const icons: Array<{ id: string; iconSpec: NonNullable<ReturnType<typeof parseHarnessIconSpec>> }> = [];
  const pickableIds: string[] = [];
  for (const id in map) {
    if (!Object.hasOwn(map, id)) continue;
    const entry = map[id] ?? {};
    const iconSpec = parseHarnessIconSpec(entry.iconSpec);
    if (iconSpec !== undefined) icons.push({ id, iconSpec });
    // The model picker's rule (`isPickerHarness`), then what a Chief cannot run on: an internal
    // or transport-variant id, a Chief harness under another id (the brain's `harness_gate`
    // refuses it), and an unpickable profile. No Settings > Models filter: every harness the
    // person has shows, as in the model picker (#79893).
    if (!isPickerHarness(entry, id)) continue;
    if (HIDDEN_CHIEF_BACKENDS.has(id.toLowerCase())) continue;
    if (entry.family === "chief") continue;
    if (entry.pickable === false) continue;
    pickableIds.push(id);
  }
  if (icons.length > 0) rememberHarnessIcons(icons);
  if (pickableIds.length > 1) {
    const defaultHarness = listed.defaultHarness;
    pickableIds.sort((a, b) => (a === defaultHarness ? -1 : b === defaultHarness ? 1 : a < b ? -1 : a > b ? 1 : 0));
  }
  const catalogIndex = getCatalogIndex(bundledCatalog);
  const result: HomeChiefBackend[] = [];
  for (let i = 0; i < pickableIds.length; i += 1) {
    const id = pickableIds[i]!;
    const entry = map[id] ?? {};
    const indexed = catalogIndex.get(id.toLowerCase());
    const catalog = indexed?.harness;
    const catalogModels = indexed?.activeModels ?? [];
    const catalogById = indexed?.byId;
    const name = chiefBackendDisplayName(id, typeof entry.displayName === "string" ? entry.displayName : undefined);
    // A profile's declared models: acpmux sends each as its id (a string) or as `{id, name}`.
    // Drop acpmux's placeholder "Default (Claude Code's choice)" row so only real models list.
    const own = Array.isArray(entry.models) ? parseRawModels(entry.models as readonly unknown[]) : [];
    const rawModels = own.length > 0 ? own : probedRaw.has(id) ? parseRawModels(probedRaw.get(id)!) : [];
    const resolvedModels: HomeChiefBackend["models"] = [];
    if (rawModels.length > 0) {
      for (let j = 0; j < rawModels.length; j += 1) {
        const m = rawModels[j]!;
        let ref: CatalogModelEntry | undefined;
        if (catalogById) {
          ref = catalogById.get(m.id);
          if (!ref) {
            const slash = m.id.lastIndexOf("/");
            ref = slash >= 0 ? catalogById.get(m.id.slice(slash + 1)) : undefined;
          }
        }
        const efforts = sortEfforts(m.efforts.length > 0 ? m.efforts : (ref?.efforts ?? []));
        const defaultEffort =
          m.defaultEffort ??
          (ref?.defaultEffort && efforts.includes(ref.defaultEffort) ? ref.defaultEffort : undefined);
        const label =
          ref?.shortName ||
          (m.name && m.name !== m.id
            ? chiefShortModelName(m.name, name)
            : chiefShortModelName(ref?.name ?? m.id, name));
        resolvedModels.push({
          id: m.id,
          name: label,
          efforts,
          ...(defaultEffort ? { defaultEffort } : {}),
        });
      }
    } else {
      for (let j = 0; j < catalogModels.length; j += 1) {
        const entryModel = catalogModels[j]!;
        resolvedModels.push({
          id: entryModel.id,
          name: entryModel.shortName || chiefShortModelName(entryModel.name, name),
          efforts: sortEfforts(entryModel.efforts ?? []),
          ...(entryModel.defaultEffort ? { defaultEffort: entryModel.defaultEffort } : {}),
        });
      }
    }
    const unavailable = typeof entry.unavailable === "string" && entry.unavailable ? entry.unavailable : undefined;
    let defaultModel: string | undefined;
    if (catalog?.defaultModel) {
      for (let j = 0; j < resolvedModels.length; j += 1) {
        if (resolvedModels[j]!.id === catalog.defaultModel) {
          defaultModel = catalog.defaultModel;
          break;
        }
      }
    }
    defaultModel ??= resolvedModels[0]?.id;
    result.push({
      id,
      name,
      models: resolvedModels,
      ...(defaultModel ? { defaultModel } : {}),
      ...(unavailable ? { unavailable } : {}),
    });
  }
  return result;
}

/** Every harness id `cmux.chief.backend.list` names, terminal ones included (`parseBackends`
 * leaves those out of the picker, but an id they have is still taken). */
export function parseHarnessIds(answer: unknown): string[] {
  return Object.keys(listedHarnesses(answer).map);
}

function listedHarnesses(answer: unknown) {
  const fields = (answer ?? {}) as { harnesses?: unknown };
  const listed = (fields.harnesses ?? {}) as { harnesses?: unknown; defaultHarness?: unknown };
  const map = (listed.harnesses ?? {}) as Record<string, Record<string, unknown>>;
  return { map, listed };
}

function model(entry: unknown): HomeChiefBackend["models"][number] {
  const raw = (typeof entry === "string" ? { id: entry } : (entry ?? {})) as Record<string, unknown>;
  const id = String(raw.id ?? raw.modelId ?? "");
  const efforts = Array.isArray(raw.efforts) ? raw.efforts.filter((e): e is string => typeof e === "string") : [];
  const defaultEffort =
    typeof raw.defaultEffort === "string"
      ? raw.defaultEffort
      : typeof raw.default_effort === "string"
        ? raw.default_effort
        : undefined;
  return {
    id,
    name: typeof raw.name === "string" && raw.name ? raw.name : id,
    efforts,
    ...(defaultEffort ? { defaultEffort } : {}),
  };
}

function parseDoctor(answer: unknown): HomeChiefDoctor {
  const fields = (answer ?? {}) as { ok?: unknown; steps?: unknown };
  const steps = Array.isArray(fields.steps)
    ? (fields.steps as Record<string, unknown>[]).map((step) => ({
        name: String(step.name ?? ""),
        ok: step.ok === true,
        ...(typeof step.detail === "string" && step.detail ? { detail: step.detail } : {}),
        ...(typeof step.fix === "string" && step.fix ? { fix: step.fix } : {}),
      }))
    : [];
  return { ok: fields.ok === true, steps };
}

/** The host's Chief calls (the app's page relay and harness center), shared by Home and Settings. */
export class ChiefHost {
  private nextKey = 0;

  constructor(private readonly host: Pick<PageClient, "call">) {}

  key(kind: string): string {
    return `chief-${kind}-${Date.now().toString(36)}-${(this.nextKey++).toString(36)}`;
  }

  /** The Chief records, by the host's relay (Settings has no daemon connection of its own). */
  async list(): Promise<HomeChief[]> {
    const listed = await this.host.call<{ chiefs?: Record<string, unknown>[] }>("cmux.chief.profile.list", SELECTORS);
    return (listed.chiefs ?? []).map(chiefRecord);
  }

  /** The Chief records and whether creating additional Chiefs is enabled (`can_create`). */
  async listWithPolicy(): Promise<{ chiefs: HomeChief[]; canCreate: boolean }> {
    const listed = await this.host.call<{ chiefs?: Record<string, unknown>[]; can_create?: boolean }>(
      "cmux.chief.profile.list",
      SELECTORS,
    );
    return {
      chiefs: (listed.chiefs ?? []).map(chiefRecord),
      canCreate: listed.can_create !== false,
    };
  }

  /** The raw list (the Home page checks the relay reaches its own owner). */
  rawList(): Promise<{ chiefs?: Record<string, unknown>[]; can_create?: boolean }> {
    return this.host.call("cmux.chief.profile.list", SELECTORS);
  }

  async picture(chief: string): Promise<{ mediaType: string; data: string } | null> {
    const read = await this.host.call<{ avatar?: Record<string, unknown> | null }>("cmux.chief.profile.avatar.get", {
      ...SELECTORS,
      chief,
    });
    const avatar = read.avatar;
    if (!avatar || typeof avatar.data !== "string") return null;
    return { mediaType: String(avatar.media_type ?? avatar.mediaType ?? "image/png"), data: avatar.data };
  }

  async setPicture(chief: string, picture: { mediaType: string; data: string } | null): Promise<void> {
    await this.host.call("cmux.chief.profile.avatar.set", {
      ...SELECTORS,
      chief,
      ...(picture ? { media_type: picture.mediaType, data: picture.data } : { clear: true }),
      idempotency_key: this.key("picture"),
    });
  }

  async create(fields: Record<string, unknown>): Promise<HomeChief> {
    const made = await this.host.call<{ value: Record<string, unknown> }>("cmux.chief.profile.create", {
      ...SELECTORS,
      ...fields,
      idempotency_key: this.key("create"),
    });
    return chiefRecord(made.value);
  }

  async update(chief: string, fields: Record<string, unknown>): Promise<HomeChief | undefined> {
    const changed = await this.host.call<{ value?: Record<string, unknown> }>("cmux.chief.profile.update", {
      ...SELECTORS,
      chief,
      ...fields,
      idempotency_key: this.key("update"),
    });
    return changed?.value ? chiefRecord(changed.value) : undefined;
  }

  async history(chief: string): Promise<HomeChiefRevision[]> {
    return parseHistory(await this.host.call("cmux.chief.profile.history", { ...SELECTORS, chief, limit: 100 }));
  }

  /** `chief.profile.undo`: back to `toRev`, else the revision before the current one, as a new
   * revision; `expected_rev` refuses it when the record changed since the editor read it. */
  async undo(chief: HomeChief, toRev?: number): Promise<HomeChief | undefined> {
    const changed = await this.host.call<{ value?: Record<string, unknown> }>("cmux.chief.profile.undo", {
      ...SELECTORS,
      chief: chief.id,
      expected_rev: chief.rev,
      ...(toRev !== undefined ? { to_rev: toRev } : {}),
      idempotency_key: this.key("undo"),
    });
    return changed?.value ? chiefRecord(changed.value) : undefined;
  }

  async backends(): Promise<HomeChiefBackend[]> {
    const [answer, catalog] = await Promise.all([
      this.host.call("cmux.chief.backend.list", {}),
      loadBundledCatalog().catch(() => getBundledCatalogFallback() ?? EMPTY_MODEL_CATALOG),
    ]);
    return parseBackends(answer, catalog);
  }

  async harnessIds(): Promise<string[]> {
    return parseHarnessIds(await this.host.call("cmux.chief.backend.list", {}));
  }

  async addBackend(backend: HomeChiefByoBackend): Promise<string> {
    const added = await this.host.call<{ id?: unknown }>("cmux.chief.backend.add", backend);
    if (typeof added?.id !== "string" || !added.id) throw new Error("the host added no harness");
    return added.id;
  }

  async checkBackend(id: string, chief?: string): Promise<HomeChiefDoctor> {
    const params = chief ? { id, prompt: true, chief } : { id, prompt: true };
    return parseDoctor(await this.host.call("cmux.chief.backend.doctor", params));
  }

  /** Settings' own remove (`cmux.settings.agents.run`), which the Settings page serves. */
  async removeBackend(id: string): Promise<void> {
    await this.host.call("cmux.settings.agents.run", { action: "remove", id });
  }
}

/** The Settings Chiefs card's editor service: every call through the host. */
export class HostChiefEditor implements ChiefEditorService {
  readonly grants = true;

  constructor(
    private readonly host: ChiefHost,
    private readonly done: (saved: boolean) => void,
    private readonly fail: (message: string) => void,
  ) {}

  async create(save: ChiefSave): Promise<boolean> {
    try {
      const made = await this.host.create({
        display_name: save.profile.name.trim(),
        role: save.profile.role.trim(),
        ...gestureFields(undefined, save),
      });
      if (save.picture) await this.host.setPicture(made.id, save.picture);
      this.done(true);
      return true;
    } catch (error) {
      this.fail(describeError(error));
      return false;
    }
  }

  async update(before: HomeChief, save: ChiefSave): Promise<boolean> {
    try {
      const fields: Record<string, unknown> = gestureFields(before, save);
      if (save.profile.name.trim() !== before.name) fields.display_name = save.profile.name.trim();
      if (save.profile.role.trim() !== before.role) fields.role = save.profile.role.trim();
      let hasFields = false;
      for (const key in fields) {
        if (Object.hasOwn(fields, key)) {
          hasFields = true;
          break;
        }
      }
      if (hasFields) await this.host.update(before.id, fields);
      if (save.picture !== undefined && (save.picture !== null || before.avatar))
        await this.host.setPicture(before.id, save.picture);
      this.done(true);
      return true;
    } catch (error) {
      this.fail(describeError(error));
      return false;
    }
  }

  close(): void {
    this.done(false);
  }

  history(chief: string): Promise<HomeChiefRevision[]> {
    return this.host.history(chief);
  }

  undo(chief: HomeChief, toRev?: number): Promise<HomeChief | undefined> {
    return this.host.undo(chief, toRev);
  }

  backends(): Promise<HomeChiefBackend[]> {
    return this.host.backends();
  }

  harnessIds(): Promise<string[]> {
    return this.host.harnessIds();
  }

  addBackend(backend: HomeChiefByoBackend): Promise<string> {
    return this.host.addBackend(backend);
  }

  checkBackend(id: string, chief?: string): Promise<HomeChiefDoctor> {
    return this.host.checkBackend(id, chief);
  }

  removeBackend(id: string): Promise<void> {
    return this.host.removeBackend(id);
  }
}
