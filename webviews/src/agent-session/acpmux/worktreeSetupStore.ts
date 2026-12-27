// The worktrees this pane made whose setup it follows (design/worktree-setup.md), kept apart from
// the line's view so New Worktree's model can remember one without the view.
import { setupState, type WorktreeSetupState } from "../../worktreeRecipe";

/** What `git.worktree.create` said about the setup it started. */
export type WorktreeSetupStart = { state: WorktreeSetupState; port?: number };

export const MAX_WORKTREE_SETUPS = 128;

// The worktrees this pane made whose setup it follows, by root. A chat in one of these folders
// shows the line; Dismiss, or leaving a chat whose setup is over, forgets it.
const started = new Map<string, WorktreeSetupStart>();
const listeners = new Set<() => void>();
let version = 0;
const changed = () => {
  version += 1;
  for (const listener of listeners) listener();
};

function isActiveSetupState(state: WorktreeSetupState): boolean {
  return state === "copying" || state === "running" || state === "awaiting_approval";
}

function trimStarted(keepRoot: string): void {
  while (started.size > MAX_WORKTREE_SETUPS) {
    let victim: string | undefined;
    for (const [key, entry] of started) {
      if (key === keepRoot) continue;
      if (!isActiveSetupState(entry.state)) {
        victim = key;
        break;
      }
    }
    if (victim === undefined) {
      for (const key of started.keys()) {
        if (key !== keepRoot) {
          victim = key;
          break;
        }
      }
    }
    if (victim === undefined) break;
    started.delete(victim);
  }
}

/** Remembers a setup `git.worktree.create` started (state `none`: nothing to follow). */
export function rememberWorktreeSetup(root: string, setup: unknown): WorktreeSetupStart | undefined {
  const value = (setup && typeof setup === "object" ? setup : {}) as { state?: unknown; port?: unknown };
  const state = setupState(value.state);
  if (state === "none") return undefined;
  const start: WorktreeSetupStart = { state, ...(typeof value.port === "number" ? { port: value.port } : {}) };
  started.delete(root);
  started.set(root, start);
  trimStarted(root);
  changed();
  return start;
}

export function forgetWorktreeSetup(root: string): void {
  if (started.delete(root)) changed();
}

export function startedWorktreeSetup(folder: string): WorktreeSetupStart | undefined {
  const entry = started.get(folder);
  if (!entry) return undefined;
  started.delete(folder);
  started.set(folder, entry);
  return entry;
}

export function worktreeSetupStoreSizeForTests(): number {
  return started.size;
}

export function resetWorktreeSetupsForTests(): void {
  if (started.size === 0) return;
  started.clear();
  changed();
}

export function subscribeWorktreeSetups(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

export function worktreeSetupsVersion(): number {
  return version;
}
