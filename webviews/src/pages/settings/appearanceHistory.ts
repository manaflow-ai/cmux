// Settings > Appearance's undo stack. Every appearance change (a row, the background picker, a
// theme level, a preset, a reset) is one entry of before and after states; Undo puts the before
// states back, Redo the after states. The stack is page state, never written to cmux.json: it
// lasts while the Settings page is open. A pure model, so the stack and its labels are tested
// without a page.

import { sameJson } from "../../sameJson";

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
    return a.customized === b.customized && sameJson(a.value, b.value);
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
  for (let i = 0; i < before.length; i += 1) {
    const state = before[i]!;
    const other = next.get(targetId(state));
    if (other && !sameState(state, other)) changes.push({ before: state, after: other });
  }
  return changes;
}

/** How many steps Undo keeps. */
export const HISTORY_LIMIT = 100;

export class AppearanceHistory {
  private undoStack: (HistoryEntry | undefined)[] = [];
  private undoHead = 0;
  private redoStack: HistoryEntry[] = [];
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  /** Bumped on every change, for useSyncExternalStore. */
  version = 0;

  private pushUndo(entry: HistoryEntry, enforceLimit: boolean): void {
    this.undoStack.push(entry);
    if (enforceLimit && this.undoStack.length - this.undoHead > HISTORY_LIMIT) {
      this.undoStack[this.undoHead] = undefined;
      this.undoHead += 1;
      if (this.undoHead >= HISTORY_LIMIT && this.undoHead * 2 >= this.undoStack.length) {
        this.undoStack.copyWithin(0, this.undoHead);
        this.undoStack.length -= this.undoHead;
        this.undoHead = 0;
      }
    }
  }

  private popUndo(): HistoryEntry | undefined {
    if (this.undoHead >= this.undoStack.length) return undefined;
    const entry = this.undoStack.pop();
    if (this.undoHead === this.undoStack.length) {
      this.undoStack.length = 0;
      this.undoHead = 0;
    }
    return entry;
  }

  /** Records a step; a step with no change is dropped. A new step clears Redo. */
  record(entry: HistoryEntry): boolean {
    if (entry.changes.length === 0) return false;
    this.pushUndo(entry, true);
    this.redoStack.length = 0;
    this.emit();
    return true;
  }

  get canUndo(): boolean {
    return this.undoHead < this.undoStack.length;
  }

  get canRedo(): boolean {
    return this.redoStack.length > 0;
  }

  /** The step Undo would take back. */
  get nextUndo(): HistoryEntry | null {
    return this.undoHead < this.undoStack.length ? (this.undoStack[this.undoStack.length - 1] ?? null) : null;
  }

  /** The step Redo would put back. */
  get nextRedo(): HistoryEntry | null {
    return this.redoStack[this.redoStack.length - 1] ?? null;
  }

  /** Takes the last step for undoing: the states to apply are its changes' `before`, last first. */
  takeUndo(): { entry: HistoryEntry; apply: TargetState[] } | null {
    const entry = this.popUndo();
    if (!entry) return null;
    this.redoStack.push(entry);
    this.emit();
    const apply: TargetState[] = [];
    for (let i = entry.changes.length - 1; i >= 0; i -= 1) apply.push(entry.changes[i]!.before);
    return { entry, apply };
  }

  /** Takes the last undone step for redoing: the states to apply are its changes' `after`. */
  takeRedo(): { entry: HistoryEntry; apply: TargetState[] } | null {
    const entry = this.redoStack.pop();
    if (!entry) return null;
    this.pushUndo(entry, false);
    this.emit();
    const apply: TargetState[] = [];
    for (let i = 0; i < entry.changes.length; i += 1) apply.push(entry.changes[i]!.after);
    return { entry, apply };
  }

  /** Puts a step back where it was when applying it failed (nothing changed). */
  restore(direction: "undo" | "redo", entry: HistoryEntry): void {
    if (direction === "undo") {
      const index = this.redoStack.lastIndexOf(entry);
      if (index >= 0) this.redoStack.splice(index, 1);
      this.pushUndo(entry, false);
    } else {
      for (let i = this.undoStack.length - 1; i >= this.undoHead; i -= 1) {
        if (this.undoStack[i] === entry) {
          this.undoStack.splice(i, 1);
          if (this.undoHead === this.undoStack.length) {
            this.undoStack.length = 0;
            this.undoHead = 0;
          }
          break;
        }
      }
      this.redoStack.push(entry);
    }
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
    this.redoStack.length = 0;
    this.emit();
  }

  /** Tells the bar something it shows changed (the durable history was read again). */
  changed(): void {
    this.emit();
  }

  subscribe(listener: () => void): () => void {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  }

  private emit(): void {
    this.version += 1;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    if (this.listenersSnapshot === null) this.listenersSnapshot = Array.from(this.listeners);
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }
}
