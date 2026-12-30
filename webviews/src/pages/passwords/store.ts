// The Passwords page's state owner on the page side: the profile, the three lists, the query and
// the intents. The lists are projections of the app's store (`cmux.passwords.*`); the page keeps
// no optimistic copy and never holds a password: reveal, copy and export happen in native sheets,
// and the page only learns that they finished. React reads it through `useSyncExternalStore`.
import { isPageError, type PageClient } from "../shared/pageClient";
import { OWNER_SENTENCE, userMessage } from "../shared/userMessage";
import { LINK_CLOSED, subscribePageStreams } from "../shared/pageStreams";
import { keepUnchanged, type SortMode } from "./model";
import {
  PasswordCodes,
  PasswordOps,
  type ChangedEvent,
  type PasswordException,
  type Profile,
  type SavedPasskey,
  type SavedPassword,
  type Sections,
  type StateResult,
} from "./types";

export type Connection = "connecting" | "connected" | "disconnected";

export type Notice = { kind: "failed"; message: string } | { kind: "copied" } | { kind: "exported" };

export interface PasswordsSnapshot {
  connection: Connection;
  /** True until the first lists arrive. */
  loading: boolean;
  profiles: Profile[];
  profile: string;
  sections: Sections;
  passwords: SavedPassword[];
  passkeys: SavedPasskey[];
  exceptions: PasswordException[];
  text: string;
  sort: SortMode;
  /** The sign-in whose username is in the inline editor. */
  editing?: string;
  notice?: Notice;
}

export interface PasswordsStoreOptions {
  newKey?: () => string;
}

/** The host's native op that runs one of the page's registry actions. */
const ACTION_RUN = "cmux.app.action.run";

const NO_SECTIONS: Sections = { passwords: false, passkeys: false, exceptions: false, export: false };
const EMPTY_OBJ: Record<string, unknown> = {};
const COPIED_NOTICE: Notice = { kind: "copied" };
const EXPORTED_NOTICE: Notice = { kind: "exported" };

export class PasswordsStore {
  private snapshot: PasswordsSnapshot;
  private readonly listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private generation = 0;
  private stops: Array<() => void> = [];
  private started = false;
  /** The change subscription, from the first ask until it fails or the page stops. */
  private changes?: Promise<void>;
  /** Bumped by `stop()`, so a subscription still in flight can tell it is stale. */
  private epoch = 0;
  /** Bumped on profile switches and `stop()`, so profile-scoped sheets drop stale results even after switching back. */
  private profileGeneration = 0;

  constructor(
    private readonly client: PageClient | null,
    private readonly options: PasswordsStoreOptions = EMPTY_OBJ,
  ) {
    this.snapshot = {
      connection: client ? "connecting" : "disconnected",
      loading: client !== null,
      profiles: [],
      profile: "default",
      sections: NO_SECTIONS,
      passwords: [],
      passkeys: [],
      exceptions: [],
      text: "",
      sort: "site",
    };
  }

  getSnapshot = (): PasswordsSnapshot => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    if (this.listeners.size === 1) void this.start();
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
      if (this.listeners.size === 0) this.stop();
    };
  };

  /** Subscribes to the page streams and the change stream, then loads. Idempotent. */
  async start(): Promise<void> {
    if (!this.client || this.started) return;
    this.started = true;
    try {
      // The link events first: a start whose change subscription fails while the host is gone
      // still hears the link come back and finishes then (`resume`).
      this.stops.push(
        await subscribePageStreams(this.client, { onConnection: (connected) => this.onConnection(connected) }),
      );
      await this.followChanges(this.client);
    } catch (error) {
      this.set({ loading: false, ...failure(error) });
      // Without the link events nothing hears a reconnect: a later start() begins clean.
      if (this.stops.length === 0) this.started = false;
      return;
    }
    if (!this.started) {
      this.stop();
      return;
    }
    await this.reload();
  }

  /** Follows the app's `cmux.passwords.changed`; one subscription, however many starts and reconnects ask. */
  private followChanges(client: PageClient): Promise<void> {
    if (this.changes) return this.changes;
    const epoch = this.epoch;
    const subscribing = (async () => {
      const stop = await client.subscribe<ChangedEvent>(PasswordOps.changed, (event) => {
        if (event.profile === undefined || event.profile === this.snapshot.profile) void this.reload();
      });
      // The page stopped (or stopped and started) while this was in flight: it is not this run's.
      if (epoch !== this.epoch || !this.started) return stop();
      this.stops.push(stop);
    })();
    this.changes = subscribing;
    // A failed subscription is not kept: the next start or reconnect asks again.
    subscribing.catch(() => {
      if (this.changes === subscribing) this.changes = undefined;
    });
    return subscribing;
  }

  stop(): void {
    this.started = false;
    this.epoch += 1;
    this.generation += 1;
    this.profileGeneration += 1;
    this.changes = undefined;
    for (const stop of this.stops) stop();
    this.stops = [];
  }

  private onConnection(connected: boolean): void {
    if (!connected) {
      this.set({ connection: "disconnected", loading: false });
    } else if (this.snapshot.connection === "disconnected") {
      this.set({ connection: "connecting" });
      void this.resume();
    }
  }

  /** The link came back: follow the changes if the start could not, then read the lists. */
  private async resume(): Promise<void> {
    if (!this.client) return;
    try {
      await this.followChanges(this.client);
    } catch (error) {
      this.set({ loading: false, ...failure(error) });
      return;
    }
    await this.reload();
  }

  /** Reads the capabilities and profiles, then every list the build can serve. */
  async reload(): Promise<void> {
    if (!this.client) return;
    const generation = ++this.generation;
    try {
      const state = await this.client.call<StateResult>(PasswordOps.state, {});
      if (generation !== this.generation) return;
      const known = state.profiles.some((profile) => profile.id === this.snapshot.profile);
      const profile = known ? this.snapshot.profile : state.profile;
      const sections = { ...state.sections };
      const [passwords, passkeys, exceptions] = await Promise.all([
        this.list<{ passwords: SavedPassword[] }>(sections, "passwords", PasswordOps.list, profile),
        this.list<{ passkeys: SavedPasskey[] }>(sections, "passkeys", PasswordOps.passkeysList, profile),
        this.list<{ exceptions: PasswordException[] }>(sections, "exceptions", PasswordOps.exceptionsList, profile),
      ]);
      if (generation !== this.generation) return;
      this.set({
        connection: "connected",
        loading: false,
        profiles: state.profiles,
        profile,
        sections,
        // Unchanged rows keep their objects, so the page's memoized rows draw only the changed ones.
        passwords: keepUnchanged(this.snapshot.passwords, passwords?.passwords ?? []),
        passkeys: keepUnchanged(this.snapshot.passkeys, passkeys?.passkeys ?? []),
        exceptions: keepUnchanged(this.snapshot.exceptions, exceptions?.exceptions ?? []),
      });
    } catch (error) {
      if (generation !== this.generation) return;
      this.set({ loading: false, ...failure(error) });
    }
  }

  /** One list, or null when the section is not available (a refusal marks it unavailable). */
  private async list<R>(sections: Sections, name: keyof Sections, op: string, profile: string): Promise<R | null> {
    if (!sections[name] || !this.client) return null;
    try {
      return await this.client.call<R>(op, { profile });
    } catch (error) {
      if (isPageError(error) && error.code === PasswordCodes.unavailable) {
        sections[name] = false;
        return null;
      }
      throw error;
    }
  }

  // Query.

  setText(text: string): void {
    if (text !== this.snapshot.text) this.set({ text });
  }

  setSort(sort: SortMode): void {
    if (sort !== this.snapshot.sort) this.set({ sort });
  }

  /** The `reset` page command. */
  resetQuery(): void {
    this.set({ text: "", editing: undefined });
  }

  setProfile(profile: string): void {
    if (profile === this.snapshot.profile) return;
    this.profileGeneration += 1;
    this.set({
      profile,
      editing: undefined,
      notice: undefined,
      passwords: [],
      passkeys: [],
      exceptions: [],
      loading: true,
    });
    void this.reload();
  }

  dismissNotice(): void {
    if (this.snapshot.notice) this.set({ notice: undefined });
  }

  // Inline username editor.

  editUsername(row: SavedPassword): void {
    this.set({ editing: row.id });
  }

  cancelEdit(): void {
    if (this.snapshot.editing) this.set({ editing: undefined });
  }

  async commitUsername(row: SavedPassword, text: string): Promise<void> {
    this.set({ editing: undefined });
    const username = text.trim();
    if (username === row.username) return;
    await this.write(PasswordOps.usernameSet, { id: row.id, username });
  }

  // Writes and native steps. Each asks the app; the app shows its own sheet.

  async removePassword(row: SavedPassword): Promise<void> {
    await this.write(PasswordOps.remove, { ids: [row.id] });
  }

  async removePasskey(row: SavedPasskey): Promise<void> {
    await this.write(PasswordOps.passkeyRemove, { id: row.id });
  }

  async removeException(row: PasswordException): Promise<void> {
    await this.write(PasswordOps.exceptionRemove, { id: row.id });
  }

  async reveal(row: SavedPassword): Promise<void> {
    await this.native(PasswordOps.reveal, { id: row.id });
  }

  async copy(row: SavedPassword): Promise<void> {
    if (await this.native(PasswordOps.copy, { id: row.id })) this.set({ notice: COPIED_NOTICE });
  }

  async exportAll(): Promise<void> {
    if (await this.write(PasswordOps.export, EMPTY_OBJ, false)) this.set({ notice: EXPORTED_NOTICE });
  }

  // Import. The page runs the app's person-only import actions (`cmux.app.action.run`); the
  // app opens its import window, or its browser sheet, export steps and file picker, and refuses
  // a run that no click or key in the page started. Imported sign-ins come back through
  // `cmux.passwords.changed`; the page never sees a password.

  /** Import from Browser…: the app's import window (Chrome, Arc, Edge, Firefox and others). */
  async importFromBrowser(): Promise<void> {
    await this.runAction({ action: "importFromBrowser" });
  }

  /**
   * Import from Another Browser…: the browser's export steps, then its exported files (passwords
   * CSV, bookmarks HTML, Safari's zip) into the profile the page shows.
   */
  async importFromFiles(): Promise<void> {
    await this.runAction({ action: "browser.importFromFiles", args: { profile: this.snapshot.profile } });
  }

  private async runAction(params: Record<string, unknown>): Promise<void> {
    if (!this.client) return;
    const epoch = this.epoch;
    const profileGen = this.profileGeneration;
    try {
      await this.client.call(ACTION_RUN, params);
    } catch (error) {
      if (epoch !== this.epoch || profileGen !== this.profileGeneration) return;
      this.report(error);
      return;
    }
    if (epoch !== this.epoch || profileGen !== this.profileGeneration) return;
    if (this.snapshot.notice?.kind === "failed") this.set({ notice: undefined });
  }

  /** A native step that changes nothing (reveal, copy): no idempotency key, no reload. */
  private async native(op: string, params: Record<string, unknown>): Promise<boolean> {
    if (!this.client) return false;
    const epoch = this.epoch;
    const profileGen = this.profileGeneration;
    const profile = this.snapshot.profile;
    try {
      await this.client.call(op, { profile, ...params });
    } catch (error) {
      if (epoch !== this.epoch || profileGen !== this.profileGeneration) return false;
      this.report(error);
      return false;
    }
    if (epoch !== this.epoch || profileGen !== this.profileGeneration) return false;
    if (this.snapshot.notice?.kind === "failed") this.set({ notice: undefined });
    return true;
  }

  private async write(op: string, params: Record<string, unknown>, reload = true): Promise<boolean> {
    if (!this.client) return false;
    const epoch = this.epoch;
    const profileGen = this.profileGeneration;
    const profile = this.snapshot.profile;
    try {
      await this.client.call(op, { profile, ...params, idempotency_key: this.key() });
    } catch (error) {
      if (epoch !== this.epoch || profileGen !== this.profileGeneration) return false;
      this.report(error);
      return false;
    }
    if (epoch !== this.epoch || profileGen !== this.profileGeneration) return false;
    if (this.snapshot.notice?.kind === "failed") this.set({ notice: undefined });
    // The app also sends `cmux.passwords.changed`; re-reading keeps the page right when it is late.
    if (reload) await this.reload();
    return epoch === this.epoch && profileGen === this.profileGeneration;
  }

  /** A declined sheet is the person's answer, not a failure. */
  private report(error: unknown): void {
    if (isPageError(error) && error.code === PasswordCodes.cancelled) return;
    if (isPageError(error) && error.code === PasswordCodes.unavailable) {
      // The owner words this one for the person (PasswordStrings).
      this.set({
        notice: { kind: "failed", message: userMessage(error, { [PasswordCodes.unavailable]: OWNER_SENTENCE }) },
      });
      void this.reload();
      return;
    }
    this.set(failure(error));
  }

  private key(): string {
    return this.options.newKey?.() ?? crypto.randomUUID();
  }

  private set(patch: Partial<PasswordsSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    if (this.listeners.size === 1) return this.listeners.values().next().value!();
    if (this.listeners.size < 2) return;
    const snap = (this.listenersSnapshot ??= Array.from(this.listeners));
    for (let i = 0; i < snap.length; i += 1) if (this.listeners.has(snap[i]!)) snap[i]!();
  }
}

function failure(error: unknown): Partial<PasswordsSnapshot> {
  if (isPageError(error) && error.code === LINK_CLOSED) return { connection: "disconnected" };
  return { notice: { kind: "failed", message: userMessage(error) } };
}
