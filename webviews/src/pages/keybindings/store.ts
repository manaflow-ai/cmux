// State owner for the Keyboard Shortcuts page: query, loaded table, recording flow, write intents.
// The table projects the provider (`cmux.keybindings.list`); no optimistic copy, a write re-reads
// after the provider confirms. React reads it via `useSyncExternalStore`.
import { isPageError, type PageClient } from "../shared/pageClient";
import { OWNER_SENTENCE, userMessage } from "../shared/userMessage";
import { LINK_CLOSED, subscribePageStreams } from "../shared/pageStreams";
import {
  canEditWhen,
  filterBindings,
  identity,
  isReadOnly,
  keepUnchanged,
  keyMatches,
  normalizeWhen,
  reconcileSelection,
  resettableCommands,
  sortBindings,
  strokes,
  type BindingFilter,
  type KeyFilter,
} from "./model";
import {
  CONFLICT,
  KeybindingOps,
  UNSUPPORTED,
  type Binding,
  type BindingListResult,
  type ConflictsResult,
  type RecordedEvent,
  type SetParams,
} from "./types";

export type Connection = "connecting" | "connected" | "disconnected";

/** Where recorded strokes go: the search field, or a new key for one row. */
export type Recording =
  | { target: "search" }
  | {
      target: "row";
      row: string;
      /** The row now; after a save, the keys it was saved with. */
      binding: Binding;
      key: string;
      display: string;
      held: string;
      /** Saves of this recording (the confirm light plays on each). */
      confirmed: number;
      /** Set while the recorder asks about keys that take other actions' keys. */
      prompt?: ConflictPrompt;
      /** Why the keys were not saved (app refusal: another action always runs the key); next key clears it. */
      refusal?: string;
      /** The action holding the refused keys, when the app names one. */
      refusalOwner?: string;
      /** Times the recorder said keys are taken (red light plays on each). */
      warned: number;
      /** Return came while the released keys' save was pending: that save closes the recorder. */
      closing?: boolean;
      /** This recording's number: answers for an older one change nothing. */
      session: number;
    };

/** Keys that take other actions' keys, awaiting Overwrite, Ignore or Cancel. */
export interface ConflictPrompt {
  key: string;
  display: string;
  /** Entries the keys would take (`cmux.keybindings.conflicts`). */
  conflicts: Binding[];
  /** After the answer: keep recording (a release) or close (Close, Return). */
  after: "continue" | "close";
}

export type Notice = { kind: "unsupported" } | { kind: "failed"; message: string };

export interface KeybindingsSnapshot {
  /** Whole table sorted by title then key. Ids are page ids (model.ts `keepUnchanged`). */
  bindings: Binding[];
  /** The rows the query shows. */
  rows: Binding[];
  text: string;
  keyFilter?: KeyFilter;
  /** Display glyphs of `keyFilter` when set by a conflict marker or key search. */
  keyFilterDisplay?: string;
  filter: BindingFilter;
  conflictsOnly: boolean;
  /** Commands that have a user entry or a removed default. */
  resettable: Set<string>;
  /** Row identity (model.ts `identity`). */
  selection?: string;
  /** The row whose `when` is in the inline editor. */
  editing?: string;
  recording?: Recording;
  notice?: Notice;
  /** True until the first reply arrives. */
  loading: boolean;
  connection: Connection;
}

export interface KeybindingsStoreOptions {
  newKey?: () => string;
}

export class KeybindingsStore {
  private snapshot: KeybindingsSnapshot;
  private readonly listeners = new Set<() => void>();
  private generation = 0;
  private stops: Array<() => void> = [];
  private started = false;
  /** After a write: select the row it made once the re-read shows it. */
  private pendingSelect?: { command: string; key: string; when: string | null };

  constructor(
    private readonly client: PageClient | null,
    private readonly options: KeybindingsStoreOptions = {},
  ) {
    this.snapshot = {
      bindings: [],
      rows: [],
      text: "",
      filter: "all",
      conflictsOnly: false,
      resettable: new Set(),
      loading: client !== null,
      connection: client ? "connecting" : "disconnected",
    };
  }

  getSnapshot = (): KeybindingsSnapshot => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    if (this.listeners.size === 1) void this.start();
    return () => {
      this.listeners.delete(listener);
      if (this.listeners.size === 0) this.stop();
    };
  };

  /** Subscribes to change and record streams, loads the table. Idempotent. */
  async start(): Promise<void> {
    if (!this.client || this.started) return;
    this.started = true;
    try {
      await Promise.all([
        this.tolerate(() => this.client!.subscribe(KeybindingOps.changed, () => void this.reload())),
        this.tolerate(() =>
          this.client!.subscribe<RecordedEvent>(KeybindingOps.recorded, (event) => this.onRecorded(event)),
        ),
        subscribePageStreams(this.client, { onConnection: (connected) => this.onConnection(connected) }).then(
          (stop) => {
            if (this.started) this.stops.push(stop);
            else stop();
          },
        ),
      ]);
    } catch (error) {
      this.set({ loading: false, ...failure(error) });
      return;
    }
    if (!this.started) {
      this.stop();
      return;
    }
    await this.reload();
  }

  stop(): void {
    this.started = false;
    if (this.snapshot.recording) this.endRecording();
    for (const stop of this.stops) stop();
    this.stops = [];
  }

  /** A stream the owner doesn't serve yet is fine (no live updates); other failures aren't. */
  private async tolerate(start: () => Promise<() => void>): Promise<void> {
    try {
      this.stops.push(await start());
    } catch (error) {
      if (!(isPageError(error) && error.code === "cmux.protocol.unknown_op")) throw error;
    }
  }

  private onConnection(connected: boolean): void {
    if (!connected) {
      this.set({ connection: "disconnected", loading: false });
    } else if (this.snapshot.connection === "disconnected") {
      this.set({ connection: "connecting" });
      void this.reload();
    }
  }

  async reload(): Promise<void> {
    if (!this.client) return;
    const generation = ++this.generation;
    try {
      const result = await this.client.call<BindingListResult>(KeybindingOps.list, {});
      if (generation !== this.generation) return;
      // Sort first: wire ids break ties before keepUnchanged assigns page ids.
      const bindings = keepUnchanged(this.snapshot.bindings, sortBindings(result.bindings ?? []));
      let selection = this.snapshot.selection;
      const pending = this.pendingSelect;
      if (pending) {
        const made = bindings.find(
          (b) =>
            b.command === pending.command &&
            b.source === "user" &&
            b.when === pending.when &&
            keyMatches(b.key, { key: pending.key, exact: true }),
        );
        if (made) selection = identity(made);
        this.pendingSelect = undefined;
      }
      this.set({ bindings, resettable: resettableCommands(bindings), loading: false, connection: "connected" });
      this.followRecording(bindings);
      this.refilter({ selection });
    } catch (error) {
      if (generation !== this.generation) return;
      this.set({ loading: false, ...failure(error) });
    }
  }

  /** A recording row whose keys a save changed gets a new identity on re-read; the recorder follows it.
   *  A vanished row (another edit took it) ends the recording. */
  private followRecording(bindings: readonly Binding[]): void {
    const recording = this.snapshot.recording;
    if (recording?.target !== "row") return;
    const { command, key, when } = recording.binding;
    // The saved row may carry another `when` (a default's own, not cmux.json's).
    const same = (binding: Binding) =>
      !binding.removed &&
      binding.command === command &&
      (key ? keyMatches(binding.key, { key, exact: true }) : binding.unset === true);
    const row =
      bindings.find((binding) => identity(binding) === recording.row) ??
      bindings.find((binding) => same(binding) && binding.when === when) ??
      bindings.find(same);
    if (!row) this.endRecording();
    else if (identity(row) !== recording.row)
      this.set({ recording: { ...recording, row: identity(row), binding: row } });
  }

  // Query.

  setText(text: string): void {
    if (text === this.snapshot.text && !this.snapshot.keyFilter) return;
    this.refilter({ text, keyFilter: undefined, keyFilterDisplay: undefined });
  }

  setFilter(filter: BindingFilter): void {
    const clearSameKey = this.snapshot.keyFilter?.exact;
    this.refilter({
      filter,
      conflictsOnly: filter === "conflicts",
      ...(clearSameKey ? { text: "", keyFilter: undefined, keyFilterDisplay: undefined } : {}),
    });
  }

  setConflictsOnly(conflictsOnly: boolean): void {
    this.setFilter(conflictsOnly ? "conflicts" : "all");
  }

  /** The conflict marker: every entry on the same keys. */
  showSameKeys(binding: Binding): void {
    this.refilter({
      text: binding.key,
      keyFilter: { key: binding.key, exact: true },
      keyFilterDisplay: binding.display,
      filter: "all",
      conflictsOnly: false,
    });
  }

  /** The `reset` page command: clear search and filters. */
  resetQuery(): void {
    this.refilter({
      text: "",
      keyFilter: undefined,
      keyFilterDisplay: undefined,
      filter: "all",
      conflictsOnly: false,
    });
  }

  select(selection: string | undefined): void {
    if (selection !== this.snapshot.selection) this.set({ selection });
  }

  dismissNotice(): void {
    if (this.snapshot.notice) this.set({ notice: undefined });
  }

  // Inline `when` editor.

  editWhen(binding: Binding): void {
    if (!canEditWhen(binding)) return;
    this.set({ editing: identity(binding), selection: identity(binding) });
  }

  cancelEdit(): void {
    if (this.snapshot.editing) this.set({ editing: undefined });
  }

  /** Return in the editor: a new user entry with the new `when` replaces the old one. */
  async commitWhen(binding: Binding, text: string): Promise<void> {
    this.set({ editing: undefined });
    const when = normalizeWhen(text);
    if (when === binding.when) return;
    await this.write(KeybindingOps.set, this.setParams(binding, binding.key, when));
  }

  // Recording.

  /** "Record keys" toggle: strokes fill the search and filter by key prefix. */
  async toggleSearchRecording(): Promise<void> {
    if (this.snapshot.recording) {
      this.endRecording();
      return;
    }
    // Empty field so the placeholder says it records (Esc stops).
    if (this.snapshot.text) this.setText("");
    await this.beginRecording({ target: "search" });
  }

  /** "Change keybinding": recorded strokes become this row's new keys. */
  async changeKeybinding(binding: Binding): Promise<void> {
    if (isReadOnly(binding)) return;
    if (this.snapshot.recording) this.endRecording();
    const row = identity(binding);
    this.set({ editing: undefined, selection: row });
    await this.beginRecording({
      target: "row",
      row,
      binding,
      key: "",
      display: "",
      held: "",
      confirmed: 0,
      warned: 0,
      session: ++this.sessions,
    });
  }

  /** Counts the row recordings started (`session`). */
  private sessions = 0;

  stopRecording(): void {
    if (this.snapshot.recording) this.endRecording();
  }

  /** Recorder's Close, as Return: keys so far become the row's (asking first if they take another action's); with none, just closes. */
  closeRecording(): void {
    const recording = this.snapshot.recording;
    if (recording?.target !== "row") return;
    // Keys taken or refused were never saved: Close keeps the row's keys.
    if (recording.prompt || recording.refusal) {
      this.endRecording();
      return;
    }
    // Released keys' save pending: it closes the recorder.
    if (recording.key && this.commitsNow(recording)) {
      this.set({ recording: { ...recording, closing: true } });
      return;
    }
    if (recording.key) void this.commit(recording, "close");
    else this.endRecording();
  }

  /** Answer to a conflict: `overwrite` takes the keys from other actions, then saves; `close` saves nothing and closes. A new shortcut drops the question (onRecorded). */
  async resolveConflict(choice: "overwrite" | "close"): Promise<void> {
    const recording = this.snapshot.recording;
    if (recording?.target !== "row" || !recording.prompt) return;
    const { prompt } = recording;
    if (choice === "close") {
      this.endRecording();
      return;
    }
    const asked = {
      ...recording,
      prompt: undefined,
      refusal: undefined,
      key: prompt.key,
      display: prompt.display,
      held: "",
    };
    // During the writes the recorder holds no keys: Return's release must not commit them twice.
    this.set({ recording: { ...asked, key: "" } });
    // Keys first: a save the app refuses for another reason takes nothing from other actions.
    let saved = await this.save(asked, { conflictFirst: true });
    if (saved === "failed") {
      const current = this.snapshot.recording;
      if (current?.target === "row" && current.session === recording.session && current.refusal)
        await this.recapture(current);
      return;
    }
    // Only entries the keys cover everywhere lose theirs; one running in more places keeps them there (browser-only Cmd-T never unbinds New Tab everywhere).
    for (const other of prompt.conflicts.filter((conflict) => conflict.takesAll !== false)) {
      try {
        await this.client?.call(KeybindingOps.remove, {
          command: other.command,
          key: other.key,
          when: other.when,
          idempotency_key: this.key(),
        });
      } catch (error) {
        // The keys stay the other action's: the recorder says why.
        const current = this.snapshot.recording;
        const shown = failure(error);
        // Only the asking recorder shows the reason: another row's, opened meanwhile, has its own keys; the failure goes to the page notice.
        if (current?.target === "row" && current.session === recording.session && shown.notice?.kind === "failed") {
          this.set({ recording: { ...current, refusal: shown.notice.message, warned: current.warned + 1 } });
        } else this.set(shown);
        await this.reload();
        return;
      }
    }
    // Refused only for sharing a place with the others': now they're free, so save.
    if (saved === "conflict") saved = await this.save(asked);
    else await this.reload();
    const current = this.snapshot.recording;
    // Another row's recorder took over during the writes: leave it.
    if (current?.target !== "row" || current.session !== recording.session) return;
    if (prompt.after === "close" && !current.refusal) this.endRecording();
    else await this.recapture(current);
  }

  /** Click on the recorder's keys: start over from no keys. */
  async restartRecording(): Promise<void> {
    const recording = this.snapshot.recording;
    if (recording?.target !== "row") return;
    await this.recapture({ ...recording, prompt: undefined, key: "", display: "", held: "" });
  }

  /** Recorder stays open with `recording`; only the app's capture restarts. */
  private async recapture(recording: Extract<Recording, { target: "row" }>): Promise<void> {
    if (!this.client) return;
    // `record.start` restarts capture in place: no gap where a key runs an action.
    this.set({ recording });
    await this.beginRecording(recording);
  }

  private async beginRecording(recording: Recording): Promise<void> {
    if (!this.client) return;
    this.set({ recording, notice: undefined });
    try {
      await this.client.call(KeybindingOps.recordStart, { target: recording.target });
    } catch (error) {
      this.set({ recording: undefined, ...failure(error) });
    }
  }

  /** The app's dispatcher captured a stroke (the page never reads key events). */
  private onRecorded(event: RecordedEvent): void {
    let recording = this.snapshot.recording;
    if (!recording) return;
    // A refusal shows until the next key goes down.
    if (recording.target === "row" && recording.refusal && (event.key || event.held) && !event.released) {
      recording = { ...recording, refusal: undefined, refusalOwner: undefined };
      this.set({ recording });
    }
    // Conflict question: Return overwrites, Escape cancels, a new stroke drops it and records; modifiers alone change nothing.
    if (recording.target === "row" && recording.prompt) {
      const only = strokes(event.key);
      if (event.cancelled) {
        void this.resolveConflict("close");
        return;
      }
      if (only.length === 1 && (only[0] === "return" || only[0] === "enter")) {
        void this.resolveConflict("overwrite");
        return;
      }
      // Any key down drops the question; the same keys again get the same answer at release.
      if (event.released || (!event.key && !event.held)) return;
      recording = { ...recording, prompt: undefined };
      this.set({ recording });
    }
    if (event.released) {
      // Search: key-up ends that shortcut; recording continues and the next key's shortcut replaces it as filter.
      if (recording.target === "search") return;
      // Every key is up: no modifier is held any more.
      const released = { ...recording, held: "" };
      this.set({ recording: released });
      if (released.key && !released.closing) void this.commit(released, "continue");
      return;
    }
    const finished = event.done || event.cancelled;
    if (recording.target === "search") {
      // A bare Return as first key stops the search, like Escape.
      const only = strokes(event.key);
      if (!event.cancelled && only.length === 1 && (only[0] === "return" || only[0] === "enter")) {
        this.endRecording();
        return;
      }
      if (!event.cancelled && event.key && event.key !== this.snapshot.keyFilter?.key) {
        this.refilter({
          text: event.key,
          keyFilter: { key: event.key, exact: false },
          keyFilterDisplay: event.display,
        });
      }
      if (finished) this.endRecording();
      return;
    }
    // First key of a shortcut: bare Delete removes the row's keys; bare Return (recorded as a stroke when no key came first) closes the recorder.
    if (!event.cancelled && strokes(event.key).length === 1) {
      const first = strokes(event.key)[0];
      if (first === "delete" || first === "backspace") {
        this.endRecording();
        void this.remove(recording.binding);
        return;
      }
      if (first === "return" || first === "enter") {
        // Just after a release whose save is pending: that save closes the recorder.
        if (recording.target === "row" && recording.key && this.commitsNow(recording)) {
          this.set({ recording: { ...recording, closing: true } });
          return;
        }
        this.endRecording();
        return;
      }
    }
    if (!finished) {
      // Nothing down, no stroke (modifier change after release): shown keys stay; a new key or modifier starts the next shortcut.
      if (!event.key && !event.held) {
        if (recording.held) this.set({ recording: { ...recording, held: "" } });
        return;
      }
      this.set({ recording: { ...recording, key: event.key, display: event.display, held: event.held ?? "" } });
      return;
    }
    if (event.done && event.key) {
      // Last stroke (Return, or the fourth): shown keys are these, then commit.
      const done = { ...recording, key: event.key, display: event.display, held: "" };
      this.set({ recording: done });
      void this.commit(done, "close");
    } else this.endRecording();
  }

  /** Saves new keys at once unless they take another action's (`cmux.keybindings.conflicts`); then the recorder asks (Overwrite, Ignore, Cancel) and capture stays on for Return/Escape. `after`: continue (release) or close (Close, Return, outside press). */
  private async commit(recording: Extract<Recording, { target: "row" }>, after: "continue" | "close"): Promise<void> {
    const committing = { session: recording.session, key: recording.key };
    this.committing = committing;
    try {
      await this.commitKeys(recording, after);
    } finally {
      if (this.committing === committing) this.committing = undefined;
    }
  }

  /** Keys `commit` is checking and saving; Return meanwhile waits for them. */
  private committing?: { session: number; key: string };

  /** `recording`'s keys are being checked and saved (other recordings never count). */
  private commitsNow(recording: Extract<Recording, { target: "row" }>): boolean {
    return this.committing?.session === recording.session && this.committing.key === recording.key;
  }

  private async commitKeys(
    recording: Extract<Recording, { target: "row" }>,
    after: "continue" | "close",
  ): Promise<void> {
    const { binding, key, display } = recording;
    const same = !binding.unset && keyMatches(key, { key: binding.key, exact: true });
    const { conflicts, refusal, owner } = same ? { conflicts: [] } : await this.conflictsOf(binding, key);
    const current = this.snapshot.recording;
    // Newer keys went down (or another row records) while the app answered: they decide.
    if (current?.target !== "row" || current.row !== recording.row || current.key !== key || current.prompt) return;
    const warned = current.warned + 1;
    // Refusal first: keys an action always runs never offer Overwrite.
    if (refusal) {
      // Never saved: the recorder says why and records the next shortcut.
      await this.recapture({
        ...current,
        key,
        display,
        held: "",
        warned,
        refusal,
        refusalOwner: owner,
        closing: undefined,
      });
      return;
    }
    if (conflicts.length) {
      // Taken: the recorder asks (Overwrite, or record a new shortcut).
      await this.recapture({
        ...current,
        key,
        display,
        held: "",
        warned,
        closing: undefined,
        prompt: { key, display, conflicts, after: current.closing ? "close" : after },
      });
      return;
    }
    const saved = await this.save({ ...current, key, display });
    const now = this.snapshot.recording;
    if (now?.target !== "row" || now.session !== recording.session) return;
    // A refused save keeps the recorder open on why, recording the next shortcut.
    if (saved !== "saved" && now.refusal) await this.recapture({ ...now, closing: undefined });
    else if (after === "close" || now.closing) this.endRecording();
  }

  /** Entries `key` would take from other actions, and the app's refusal; none if the app can't say. */
  private async conflictsOf(
    binding: Binding,
    key: string,
  ): Promise<{ conflicts: Binding[]; refusal?: string; owner?: string }> {
    try {
      // Same params as `set` (setParams), so the app computes the write's `when`.
      const { idempotency_key: _, ...params } = this.setParams(binding, key, binding.when);
      const result = await this.client?.call<ConflictsResult>(KeybindingOps.conflicts, params);
      return {
        conflicts: result?.bindings ?? [],
        refusal: result?.refusal,
        owner: result?.owner,
      };
    } catch {
      return { conflicts: [] };
    }
  }

  /** Saves the recording's keys as its row's (shortcut so far, release, or confirmed conflict); recording continues, light confirming. `conflictFirst`: a refusal for keys held in the same place is `conflict`, silently. */
  private async save(
    recording: Extract<Recording, { target: "row" }>,
    options: { conflictFirst?: boolean } = {},
  ): Promise<"saved" | "failed" | "conflict"> {
    const { binding, key, display } = recording;
    const same = !binding.unset && keyMatches(key, { key: binding.key, exact: true });
    // Follow the new keys before the write: the provider's `changed` re-read can beat the write's reply and must find the row by them.
    const saved: Binding = { ...binding, key, display, unset: false };
    // Current state, not the caller's copy from before its awaits (live keys, followed row).
    const now = this.snapshot.recording;
    if (now?.target === "row" && now.row === recording.row)
      this.set({ recording: { ...now, binding: saved }, notice: undefined });
    if (!same) {
      const params = this.setParams(binding, key, binding.when);
      try {
        await this.client?.call(KeybindingOps.set, params);
      } catch (error) {
        const current = this.snapshot.recording;
        const mine = current?.target === "row" && current.row === recording.row;
        if (options.conflictFirst && isPageError(error) && error.code === CONFLICT) {
          if (mine) this.set({ recording: { ...current, binding } });
          return "conflict";
        }
        const shown = failure(error);
        // A refused save shows in the recorder (keys and reason), not the page notice: the app's reason, also for keys only keybindings.json could hold.
        const why =
          shown.notice?.kind === "failed"
            ? shown.notice.message
            : shown.notice?.kind === "unsupported"
              ? userMessage(error, SENTENCES)
              : undefined;
        if (mine) {
          if (why) {
            this.set({ recording: { ...current, binding, refusal: why, warned: current.warned + 1 } });
            return "failed";
          }
          this.set({ recording: { ...current, binding } });
        }
        this.set(shown);
        return "failed";
      }
      this.pendingSelect = { command: params.command, key, when: params.when ?? null };
    }
    const current = this.snapshot.recording;
    // Still this row on these keys (a re-read may have swapped the listed row).
    if (
      current?.target === "row" &&
      current.binding.command === binding.command &&
      keyMatches(current.binding.key, { key, exact: true })
    ) {
      this.set({ recording: { ...current, confirmed: current.confirmed + 1 } });
    }
    if (!same) await this.reload();
    return "saved";
  }

  /** Ends capture on both sides; the app may have ended it already (stop is idempotent). */
  private endRecording(): void {
    this.set({ recording: undefined });
    void this.client?.call(KeybindingOps.recordStop, {}).catch(() => undefined);
  }

  // Writes.

  remove(binding: Binding): Promise<void> {
    if (isReadOnly(binding) || binding.unset) return Promise.resolve();
    return this.write(KeybindingOps.remove, {
      command: binding.command,
      key: binding.key,
      when: binding.when,
      idempotency_key: this.key(),
    });
  }

  reset(binding: Binding): Promise<void> {
    return this.write(KeybindingOps.reset, { command: binding.command, idempotency_key: this.key() });
  }

  /** Resets every modified command back to its default binding. */
  async resetAll(): Promise<void> {
    if (!this.client) return;
    const commands = [...this.snapshot.resettable];
    if (commands.length === 0) return;
    for (const command of commands) {
      try {
        await this.client.call(KeybindingOps.reset, { command, idempotency_key: this.key() });
      } catch (error) {
        this.set(failure(error));
        await this.reload();
        return;
      }
    }
    if (this.snapshot.notice) this.set({ notice: undefined });
    await this.reload();
  }

  /** Export Keymap…: the host asks where and writes the file. */
  async exportKeymap(): Promise<void> {
    if (!this.client) return;
    try {
      await this.client.call(KeybindingOps.keymapExport, {});
      if (this.snapshot.notice) this.set({ notice: undefined });
    } catch (error) {
      this.set(failure(error));
    }
  }

  /** Import Keymap…: the host asks for a file and imports; the table re-lists. */
  async importKeymap(): Promise<void> {
    if (!this.client) return;
    try {
      await this.client.call(KeybindingOps.keymapImport, {});
    } catch (error) {
      this.set(failure(error));
      return;
    }
    if (this.snapshot.notice) this.set({ notice: undefined });
    await this.reload();
  }

  private setParams(binding: Binding, key: string, when: string | null): SetParams {
    const params: SetParams = {
      command: binding.command,
      key,
      when,
      idempotency_key: this.key(),
    };
    // An unset row has no entry to replace: the new keys rebind the action.
    if (!binding.unset) params.replaces = { key: binding.key, when: binding.when };
    if (binding.args) params.args = binding.args;
    return params;
  }

  private async write(op: string, params: unknown): Promise<void> {
    if (!this.client) return;
    try {
      await this.client.call(op, params);
    } catch (error) {
      this.set(failure(error));
      return;
    }
    if (op === KeybindingOps.set) {
      const { command, key, when } = params as SetParams;
      this.pendingSelect = { command, key, when: when ?? null };
    }
    if (this.snapshot.notice) this.set({ notice: undefined });
    // The provider also sends `cmux.keybindings.changed`; re-reading covers a late event, and the generation check drops older replies.
    await this.reload();
  }

  private refilter(patch: Partial<KeybindingsSnapshot>): void {
    const next = { ...this.snapshot, ...patch };
    const rows = filterBindings(next.bindings, next);
    this.set({ ...patch, rows, selection: reconcileSelection(rows, next.selection) });
  }

  private key(): string {
    return this.options.newKey?.() ?? crypto.randomUUID();
  }

  private set(patch: Partial<KeybindingsSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    for (const listener of this.listeners) listener();
  }
}

/** The owner words these refusals (KeybindingStrings); a failed write or keymap file shows the plain sentence. */
const SENTENCES = {
  [UNSUPPORTED]: OWNER_SENTENCE,
  "cmux.keybindings.refused": OWNER_SENTENCE,
  "cmux.keybindings.conflict": OWNER_SENTENCE,
  "cmux.keybindings.read_only": OWNER_SENTENCE,
  "cmux.keybindings.invalid": OWNER_SENTENCE,
} as const;

function failure(error: unknown): Partial<KeybindingsSnapshot> {
  if (isPageError(error) && error.code === UNSUPPORTED) return { notice: { kind: "unsupported" } };
  if (isPageError(error) && error.code === LINK_CLOSED) return { connection: "disconnected" };
  return { notice: { kind: "failed", message: userMessage(error, SENTENCES) } };
}
