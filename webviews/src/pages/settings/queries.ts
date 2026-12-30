// TanStack Query over the settings transport: the page's only copy of settings data. One query
// key per scope (`["settings", "scope", "user"]`), plus the host's own lists. Writes are
// mutations with an optimistic update and a rollback on error; the owner's change event
// invalidates the scope, so another writer's change (CLI, hand edit, MDM) shows at once. No
// component keeps its own copy of a value: components read the cache (useSettingsState).
import { QueryClient } from "@tanstack/react-query";
import type { GhosttyTheme } from "../../theme/ghosttyTheme";
import type {
  AccountsState,
  DevicesState,
  Diagnostic,
  Domains,
  HarnessesState,
  HostLists,
  ModelsState,
  ListRow,
  ManagedInfo,
  RowNoteData,
  SnapshotResult,
} from "./ops";
import { revisionNumber } from "./ops";
import { rowsByKey } from "./schema";
import type { ScopeRead, SettingsScope } from "./transport";

export const settingsKeys = {
  all: ["settings"] as const,
  scope: (scope: SettingsScope) => ["settings", "scope", scope] as const,
  host: ["settings", "host"] as const,
  accounts: ["settings", "accounts"] as const,
  harnesses: ["settings", "harnesses"] as const,
  devices: ["settings", "devices"] as const,
  models: ["settings", "models"] as const,
  modelHarnesses: ["settings", "modelHarnesses"] as const,
  themeColors: ["settings", "theme-colors"] as const,
  write: ["settings", "write"] as const,
};

/** One scope's data as the page uses it. */
export type ScopeData = {
  revision: number;
  rows: ReadonlyMap<string, ListRow>;
  managed: ReadonlyMap<string, ManagedInfo>;
  diagnostics: ReadonlyMap<string, string[]>;
  /** Row notes by schema row (`RowNoteData`). */
  notes: ReadonlyMap<string, RowNoteData[]>;
  /** Every problem of the read, in file order (Advanced lists them). */
  problems: ReadonlyArray<{ path: string; message: string }>;
  domains: Domains;
};

export type HostData = HostLists;
export type AccountsData = AccountsState;
export type HarnessesData = HarnessesState;
export type DevicesData = DevicesState;
export type ModelsData = ModelsState;
export type ThemeColorsData = ReadonlyMap<string, GhosttyTheme>;

export function createSettingsQueryClient(): QueryClient {
  return new QueryClient({
    defaultOptions: {
      // The owner pushes every change (settings-changed, host-changed): data is fresh until then,
      // and a failed read is shown, not retried behind the user's back.
      // No component observes the cache (useSettingsState reads the store), so nothing would keep
      // a query alive: cached data never expires.
      queries: {
        staleTime: Number.POSITIVE_INFINITY,
        gcTime: Number.POSITIVE_INFINITY,
        retry: false,
        refetchOnWindowFocus: false,
        structuralSharing: false,
      },
      mutations: { retry: false },
    },
  });
}

const EMPTY_PROBLEMS: ReadonlyArray<{ path: string; message: string }> = Object.freeze([]);
const EMPTY_DOMAINS_INPUT: Partial<Domains> = {};

/** A transport read as the page's scope data. */
export function scopeData({ rows, snapshot }: ScopeRead): ScopeData {
  const rowMap = new Map<string, ListRow>();
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    rowMap.set(row.key, row);
  }
  const managedMap = new Map<string, ManagedInfo>();
  const managedRaw = snapshot.managed;
  if (managedRaw) {
    for (const key in managedRaw) {
      if (Object.prototype.hasOwnProperty.call(managedRaw, key)) managedMap.set(key, managedRaw[key]!);
    }
  }
  const rawDiagnostics = snapshot.diagnostics;
  let problems: ReadonlyArray<{ path: string; message: string }> = EMPTY_PROBLEMS;
  if (rawDiagnostics && rawDiagnostics.length > 0) {
    const list: Array<{ path: string; message: string }> = [];
    for (let i = 0; i < rawDiagnostics.length; i += 1) {
      const diagnostic = rawDiagnostics[i]!;
      list.push({
        path: Array.isArray(diagnostic.path) ? diagnostic.path.join(".") : diagnostic.path,
        message: diagnostic.message,
      });
    }
    problems = list;
  }
  return {
    revision: revisionNumber(snapshot.revision),
    rows: rowMap,
    managed: managedMap,
    diagnostics: rawDiagnostics && rawDiagnostics.length > 0 ? diagnosticsByKey(rawDiagnostics) : new Map(),
    notes: snapshot.notes && snapshot.notes.length > 0 ? notesByKey(snapshot.notes) : new Map(),
    problems,
    domains: publishedDomains(snapshot),
  };
}

/**
 * `next` with every row, managed entry, diagnostic list and domain list that reads the same as in
 * `previous` kept as `previous`'s object. A re-read after one key changed then changes one row's
 * object, so only that row's subscribers render again.
 */
export function shareScope(previous: ScopeData | undefined, next: ScopeData): ScopeData {
  if (!previous) return next;
  return {
    revision: next.revision,
    rows: shareMap(previous.rows, next.rows),
    managed: shareMap(previous.managed, next.managed),
    diagnostics: shareMap(previous.diagnostics, next.diagnostics),
    notes: shareMap(previous.notes, next.notes),
    problems: deepEqual(previous.problems, next.problems) ? previous.problems : next.problems,
    domains: deepEqual(previous.domains, next.domains) ? previous.domains : next.domains,
  };
}

/** Structural equality for JSON-shaped values, avoiding JSON.stringify allocations in hot paths. */
export function deepEqual(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || a === null || typeof b !== "object" || b === null) return false;
  if (Array.isArray(a)) {
    if (!Array.isArray(b) || a.length !== b.length) return false;
    for (let index = 0; index < a.length; index += 1) {
      if (!deepEqual(a[index], b[index])) return false;
    }
    return true;
  }
  if (Array.isArray(b)) return false;
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let keysA = 0;
  for (const key in objA) {
    if (!Object.prototype.hasOwnProperty.call(objA, key)) continue;
    const valA = objA[key];
    if (valA === undefined) continue;
    keysA += 1;
    if (!Object.prototype.hasOwnProperty.call(objB, key) || !deepEqual(valA, objB[key])) return false;
  }
  let keysB = 0;
  for (const key in objB) {
    if (Object.prototype.hasOwnProperty.call(objB, key) && objB[key] !== undefined) keysB += 1;
  }
  return keysA === keysB;
}

function shareMap<V>(previous: ReadonlyMap<string, V>, next: ReadonlyMap<string, V>): ReadonlyMap<string, V> {
  if (previous === next || (previous.size === 0 && next.size === 0)) return previous;
  let changed = previous.size !== next.size;
  const out = new Map<string, V>();
  for (const [key, value] of next) {
    const old = previous.get(key);
    if (old !== undefined && deepEqual(old, value)) out.set(key, old);
    else {
      out.set(key, value);
      changed = true;
    }
  }
  return changed ? out : previous;
}

export type Write =
  | { kind: "set"; key: string; value: unknown }
  | { kind: "reset"; key: string }
  | { kind: "resetAll" };

function applyOptimisticWrite(rows: Map<string, ListRow>, write: Write): void {
  const apply = (key: string, value: unknown) => {
    const row = rows.get(key);
    if (!row || row.managed) return;
    rows.set(key, {
      ...row,
      value,
      stored: write.kind === "set" ? value : null,
      customized: !deepEqual(value, row.default),
    });
  };
  if (write.kind === "set") apply(write.key, write.value);
  else if (write.kind === "reset") apply(write.key, rows.get(write.key)?.default);
  else for (const [key, row] of rows) if (!rowsByKey.get(key)?.kept_on_reset_all) apply(key, row.default);
}

/** The scope as it reads once `write` lands, shown while the owner confirms it. */
export function optimistic(data: ScopeData, write: Write): ScopeData {
  const rows = new Map(data.rows);
  applyOptimisticWrite(rows, write);
  return { ...data, rows };
}

/** The scope as it reads once every write in `writes` lands in order, with one rows Map copy. */
export function optimisticAll(data: ScopeData, writes: readonly Write[]): ScopeData {
  if (writes.length === 0) return data;
  const rows = new Map(data.rows);
  for (const write of writes) applyOptimisticWrite(rows, write);
  return { ...data, rows };
}

function publishedDomains(snapshot: SnapshotResult): Domains {
  const domains = snapshot.domains ?? EMPTY_DOMAINS_INPUT;
  return {
    themes: domains.themes ?? [],
    font_families: domains.font_families ?? [],
    ui_font_families: domains.ui_font_families ?? [],
    sounds: domains.sounds ?? [],
    recent_fonts: domains.recent_fonts ?? [],
  };
}

/** The schema row a dotted path belongs to: the row whose key equals the path or is its prefix. */
function rowKeyOf(path: string): string {
  let key = path;
  while (key && !rowsByKey.has(key)) {
    const dot = key.lastIndexOf(".");
    key = dot >= 0 ? key.slice(0, dot) : "";
  }
  return key;
}

/** Diagnostics keyed by schema row. */
function diagnosticsByKey(diagnostics: Diagnostic[]): Map<string, string[]> {
  const out = new Map<string, string[]>();
  for (let i = 0; i < diagnostics.length; i += 1) {
    const diagnostic = diagnostics[i]!;
    const key = rowKeyOf(Array.isArray(diagnostic.path) ? diagnostic.path.join(".") : diagnostic.path);
    if (!key) continue;
    const list = out.get(key);
    if (list) list.push(diagnostic.message);
    else out.set(key, [diagnostic.message]);
  }
  return out;
}

/** Row notes keyed by schema row. */
function notesByKey(notes: RowNoteData[]): Map<string, RowNoteData[]> {
  const out = new Map<string, RowNoteData[]>();
  for (let i = 0; i < notes.length; i += 1) {
    const note = notes[i]!;
    const key = rowKeyOf(note.path);
    if (!key) continue;
    const list = out.get(key);
    if (list) list.push(note);
    else out.set(key, [note]);
  }
  return out;
}
