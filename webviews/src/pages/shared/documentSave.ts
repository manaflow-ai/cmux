import { isPageError, type PageClient } from "./pageClient";

type SaveStatus = "saved" | "edited" | "saving" | "failed";

export interface DocumentSaveResult {
  hash: string;
}

/** Details of a save conflict, or a watcher event's disk version. */
export interface DocumentConflict {
  hash: string | null;
  text?: string;
  deleted?: boolean;
}

/** A disk change. `unavailable` reports the file's machine and leaves the text alone. */
export interface DocumentChange extends DocumentConflict {
  path: string;
  unavailable?: string | null;
}

interface SaveState {
  status: SaveStatus;
  conflict: DocumentConflict | null;
  unavailable: string | null;
}

interface SaveEffects {
  state(): SaveState;
  set(patch: Partial<SaveState>): void;
  diskChanged(change: DocumentChange): void;
  isDirty(): boolean;
  replace(text: string, hash: string | null): void;
  cancelAutosave(): void;
  shouldSaveAgain(): boolean;
  save(): Promise<void>;
  edited(): void;
}

/** Serializes writes against the file's last known disk version. */
export class DocumentSave {
  text = "";
  hash: string | null = null;
  private saving: Promise<void> | null = null;
  private queued = false;
  private pendingChange: DocumentChange | null = null;

  constructor(
    private readonly operation: { save: string; conflict: string; log: string },
    private readonly effects: SaveEffects,
  ) {}

  setBaseline(text: string, hash: string | null): void {
    this.text = text;
    this.hash = hash;
  }

  /** A caller arriving during a write waits for that write and requests another pass. */
  queueSave(): Promise<void> | null {
    if (this.saving) this.queued = true;
    return this.saving;
  }

  receiveChange(change: DocumentChange): void {
    if (change.unavailable !== undefined) return this.effects.set({ unavailable: change.unavailable });
    if (this.saving) {
      this.pendingChange = change;
      return;
    }
    if (!change.deleted && change.hash === this.hash) return;
    if (!this.effects.isDirty() && !change.deleted && typeof change.text === "string") {
      this.effects.replace(change.text, change.hash);
      return;
    }
    this.effects.cancelAutosave();
    this.effects.set({ conflict: { hash: change.hash, text: change.text, deleted: change.deleted } });
  }

  async write(client: PageClient, path: string, text: string, commit: () => "saved" | "edited"): Promise<void> {
    this.effects.set({ status: "saving" });
    this.saving = (async () => {
      try {
        const result = await client.call<DocumentSaveResult>(this.operation.save, { path, text, baseHash: this.hash });
        this.text = text;
        this.hash = result.hash;
        this.effects.set({ status: commit() });
      } catch (error) {
        if (isPageError(error) && error.code === this.operation.conflict) {
          const details = (error.details ?? {}) as DocumentConflict;
          this.effects.set({
            status: "edited",
            conflict: { hash: details.hash ?? null, text: details.text, deleted: details.deleted },
          });
        } else {
          console.error(this.operation.log, error);
          this.effects.set({ status: "failed" });
        }
      }
    })();
    try {
      await this.saving;
    } finally {
      this.saving = null;
    }

    // Reconcile the latest watcher notification against the new baseline before any retry.
    const change = this.pendingChange;
    this.pendingChange = null;
    if (change !== null) this.effects.diskChanged(change);
    if (this.queued) {
      this.queued = false;
      if (!this.effects.state().conflict && this.effects.shouldSaveAgain()) await this.effects.save();
    } else if (this.effects.state().status === "edited" && !this.effects.state().conflict) {
      this.effects.edited();
    }
  }

  reloadFromDisk(): void {
    const conflict = this.effects.state().conflict;
    if (!conflict || conflict.deleted || typeof conflict.text !== "string") return;
    this.effects.set({ conflict: null });
    this.effects.replace(conflict.text, conflict.hash);
  }

  async keepMine(): Promise<void> {
    const conflict = this.effects.state().conflict;
    if (!conflict) return;
    this.hash = conflict.deleted ? null : conflict.hash;
    this.text = conflict.deleted ? "" : (conflict.text ?? "");
    this.effects.set({ conflict: null, status: "edited" });
    await this.effects.save();
  }
}
