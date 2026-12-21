// Settings > Appearance's undo stack. Every appearance change (a row, the background picker, a
// theme level, a preset, a reset) is one entry of before and after states; Undo puts the before
// states back, Redo the after states. The stack is page state, never written to cmux.json: it
// lasts while the Settings page is open. A pure model, so the stack and its labels are tested
// without a page.

/** One setting's state: `customized` false means unset (the default), whatever `value` says. */
export type KeyState = { kind: "setting"; key: string; value: unknown; customized: boolean };
/** One theme level of the active window (`cmux.settings.theme.set`); null spec is the Ghostty config. */
export type ThemeState = { kind: "theme"; level: string; spec: string | null };
/** One workspace's own background (`field` "value", null follows appearance.background) or its own
 * glass tint over art (`field` "opacity", null follows All Workspaces), through
 * `cmux.settings.backdrop.workspace.set`. `title` is the workspace's name, for the step's label. */
export type WorkspaceState = {
  kind: "workspace";
  workspace: string;
  title: string;
  field: "value" | "opacity";
  value: string | number | null;
};
export type TargetState = KeyState | ThemeState | WorkspaceState;

/** One target before and after a change. */
export type Change = { before: TargetState; after: TargetState };

/** One undoable step: what the buttons' tooltips name ("Wallpaper → Shuffle Paintings"). */
export type HistoryEntry = {
  label: string;
  changes: Change[];
  /** The durable history's revisions this step's writes of the settings file produced (durableHistory.ts):
   * Undo takes them back with settings.undo. Empty or absent: the file holds nothing of the step. */
  revisions?: number[];
  /** The durable history's newest revision when the step was recorded, undone or redone. */
  head?: number;
  /** On the Redo side: the revision of the step's first settings.undo, which Redo restores. */
  redoFrom?: number;
};

/** The identity of a target, so two states of one target compare. */
export function targetId(state: TargetState): string {
  if (state.kind === "workspace") return `workspace:${state.workspace}:${state.field}`;
  return state.kind === "setting" ? `setting:${state.key}` : `theme:${state.level}`;
}

/** Whether two states of one target show the same thing. */
export function sameState(a: TargetState, b: TargetState): boolean {
  if (a.kind === "setting" && b.kind === "setting") {
    if (!a.customized && !b.customized) return true;
    return a.customized === b.customized && sameJsonValue(a.value, b.value);
  }
  if (a.kind === "theme" && b.kind === "theme") return a.spec === b.spec;
  if (a.kind === "workspace" && b.kind === "workspace") return a.value === b.value;
  return false;
}

/** The changes between two state lists of the same targets, in `before`'s order; unchanged
 * targets are left out. */
export function diff(before: readonly TargetState[], after: readonly TargetState[]): Change[] {
  const next = new Map<string, TargetState>();
  for (let i = 0; i < after.length; i += 1) {
    const state = after[i]!;
    next.set(targetId(state), state);
  }
  const changes: Change[] = [];
  for (const state of before) {
    const other = next.get(targetId(state));
    if (other && !sameState(state, other)) changes.push({ before: state, after: other });
  }
  return changes;
}

/** How many steps Undo keeps. */
export const HISTORY_LIMIT = 100;

export class AppearanceHistory {
  private undoStack: HistoryEntry[] = [];
  private redoStack: HistoryEntry[] = [];
  private listeners = new Set<() => void>();
  /** Bumped on every change, for useSyncExternalStore. */
  version = 0;

  /** Records a step; a step with no change is dropped. A new step clears Redo. */
  record(entry: HistoryEntry): boolean {
    if (entry.changes.length === 0) return false;
    this.undoStack.push(entry);
    if (this.undoStack.length > HISTORY_LIMIT) this.undoStack.shift();
    this.redoStack = [];
    this.emit();
    return true;
  }

  get canUndo(): boolean {
    return this.undoStack.length > 0;
  }

  get canRedo(): boolean {
    return this.redoStack.length > 0;
  }

  /** The step Undo would take back. */
  get nextUndo(): HistoryEntry | null {
    return this.undoStack[this.undoStack.length - 1] ?? null;
  }

  /** The step Redo would put back. */
  get nextRedo(): HistoryEntry | null {
    return this.redoStack[this.redoStack.length - 1] ?? null;
  }

  /** Takes the last step for undoing: the states to apply are its changes' `before`, last first. */
  takeUndo(): { entry: HistoryEntry; apply: TargetState[] } | null {
    const entry = this.undoStack.pop();
    if (!entry) return null;
    this.redoStack.push(entry);
    this.emit();
    return { entry, apply: [...entry.changes].reverse().map((change) => change.before) };
  }

  /** Takes the last undone step for redoing: the states to apply are its changes' `after`. */
  takeRedo(): { entry: HistoryEntry; apply: TargetState[] } | null {
    const entry = this.redoStack.pop();
    if (!entry) return null;
    this.undoStack.push(entry);
    this.emit();
    return { entry, apply: entry.changes.map((change) => change.after) };
  }

  /** Puts a step back where it was when applying it failed (nothing changed). */
  restore(direction: "undo" | "redo", entry: HistoryEntry): void {
    const [from, to] = direction === "undo" ? [this.redoStack, this.undoStack] : [this.undoStack, this.redoStack];
    const index = from.lastIndexOf(entry);
    if (index >= 0) from.splice(index, 1);
    to.push(entry);
    this.emit();
  }

  /** Puts a step undone outside this stack (another writer's change, through settings.undo) on
   * the Redo side. */
  pushUndone(entry: HistoryEntry): void {
    this.redoStack.push(entry);
    this.emit();
  }

  /** Drops every Redo step (a change came after the undo). */
  clearRedo(): void {
    if (this.redoStack.length === 0) return;
    this.redoStack = [];
    this.emit();
  }

  /** Tells the bar something it shows changed (the durable history was read again). */
  changed(): void {
    this.emit();
  }

  subscribe(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private emit(): void {
    this.version += 1;
    for (const listener of this.listeners) listener();
  }
}

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  if (value === null) return null;
  const t = typeof value;
  if (t !== "object" && t !== "bigint") return value;
  let current = value;
  const toJSON = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJSON === "function") current = toJSON.call(current, key);
  if (typeof current === "object" && current !== null) {
    if (current instanceof Number) return Number(current);
    if (current instanceof String) return String(current);
    if (current instanceof Boolean) return current.valueOf();
  }
  return current;
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray && (isOmittedJsonProp(a) || isOmittedJsonProp(b))) {
    return isOmittedJsonProp(a) && isOmittedJsonProp(b);
  }
  const aNullish = a === null || (typeof a === "number" && !Number.isFinite(a)) || (inArray && isOmittedJsonProp(a));
  const bNullish = b === null || (typeof b === "number" && !Number.isFinite(b)) || (inArray && isOmittedJsonProp(b));
  if (aNullish || bNullish) return aNullish && bNullish;
  if (typeof a !== "object" || typeof b !== "object") return false;
  const aIsArr = Array.isArray(a);
  if (aIsArr !== Array.isArray(b)) return false;
  if (aIsArr) {
    const arrA = a as readonly unknown[];
    const arrB = b as readonly unknown[];
    if (arrA.length !== arrB.length) return false;
    for (let i = 0; i < arrA.length; i += 1) {
      const rawA = arrA[i];
      const rawB = arrB[i];
      if (rawA === rawB && (rawA === null || (typeof rawA !== "object" && typeof rawA !== "bigint"))) continue;
      if (!sameNormalizedJsonValue(normalizeJsonValue(rawA, String(i)), normalizeJsonValue(rawB, String(i)), true)) {
        return false;
      }
    }
    return true;
  }
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.hasOwn(objA, key)) continue;
    const rawA = objA[key];
    const tA = typeof rawA;
    if (rawA === null || tA === "string" || tA === "number" || tA === "boolean") {
      aCount += 1;
      if (!Object.hasOwn(objB, key)) return false;
      const rawB = objB[key];
      if (rawA === rawB) continue;
      const vb = normalizeJsonValue(rawB, key);
      if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(rawA, vb, false)) return false;
      continue;
    }
    const va = normalizeJsonValue(rawA, key);
    if (isOmittedJsonProp(va)) continue;
    aCount += 1;
    if (!Object.hasOwn(objB, key)) return false;
    const vb = normalizeJsonValue(objB[key], key);
    if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(va, vb, false)) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (!Object.hasOwn(objB, key)) continue;
    const rawB = objB[key];
    const tB = typeof rawB;
    if (rawB === null || tB === "string" || tB === "number" || tB === "boolean") {
      bCount += 1;
    } else {
      const vb = normalizeJsonValue(rawB, key);
      if (typeof vb === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
      if (!isOmittedJsonProp(vb)) bCount += 1;
    }
  }
  return aCount === bCount;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}
