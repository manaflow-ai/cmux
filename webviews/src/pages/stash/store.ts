// The Stashed Tabs page's state owner on the page side: the daemon's stashes (`stash.list`), the
// search text, the inline OneTab paste box, and the intents. The page keeps no optimistic copy: a
// change re-reads after its owner confirms, and every stash change anywhere (`stash-changed`)
// re-reads. Only a delete hides its members at once, while the app's Undo toast is up.
import { AutoRetryLoop } from "../../agent-session/acpmux/autoRetry";
import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageError, type PageClient } from "../shared/pageClient";
import { userMessage } from "../shared/userMessage";
import { LINK_CLOSED, subscribePageStreams } from "../shared/pageStreams";
import { keepUnchanged, memberKey, normalized, parseOneTab, visibleGroups } from "./model";
import {
  StashOps,
  type StashDeleted,
  type StashGroup,
  type StashImported,
  type StashMutation,
  type StashMember,
  type StashRecord,
} from "./types";

export type Connection = "connecting" | "connected" | "disconnected";

/** What the notice line under the header says; the view words it. */
export type StashNotice =
  | { kind: "error"; message: string }
  | { kind: "nothingToImport" }
  | { kind: "imported"; imported: number; skipped: number };

export interface StashSnapshot {
  /** Every stash, newest first, without members whose delete waits on its Undo toast. */
  groups: StashGroup[];
  query: string;
  importOpen: boolean;
  importText: string;
  /** True while a restore or an import is in flight: the page's controls are off. */
  busy: boolean;
  /** True until the first read answers. */
  loading: boolean;
  connection: Connection;
  notice?: StashNotice;
}

const DEFAULT_NEW_KEY = () => crypto.randomUUID();

export class StashStore {
  private snapshot: StashSnapshot;
  private loaded: StashGroup[] = [];
  private readonly hidden = new Set<string>();
  private readonly listeners = new Set<() => void>();
  private generation = 0;
  private lifetime = 0;
  private stops: Array<() => void> = [];
  private starting = false;
  /** The `stash-changed` subscription, apart from `stops` so a reconnect can renew it. */
  private changes?: () => void;
  private subscribingChanges = false;
  /** A reconnect came while a subscribe was pending: follow again once it settles. */
  private refollowQueued = false;
  /** Counts the owner link's returns; a subscribe from before the last one is for the lost link. */
  private linkEpoch = 0;
  private changesUnsupported = false;
  /** A list read the owner refused while the link was up is asked again on its own (a lost link
   *  re-reads when it comes back); a good read clears the notice. */
  private readRetry?: AutoRetryLoop;
  private unwake?: () => void;
  /** Whether the notice is a failed read's, which the next good read clears. */
  private noticeIsRead = false;

  private readonly newKey: () => string;

  constructor(
    private readonly client: PageClient | null,
    options: { importOpen?: boolean; newKey?: () => string } = {},
  ) {
    this.newKey = options.newKey ?? DEFAULT_NEW_KEY;
    this.snapshot = {
      groups: [],
      query: "",
      importOpen: options.importOpen ?? false,
      importText: "",
      busy: false,
      loading: client !== null,
      connection: client ? "connecting" : "disconnected",
    };
  }

  getSnapshot = (): StashSnapshot => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    if (this.listeners.size === 1) void this.start();
    return () => {
      this.listeners.delete(listener);
      if (this.listeners.size === 0) this.stop();
    };
  };

  /** Follows the owner link, then stash changes, then reads the stashes. Idempotent. The link
   * comes first so a change stream that fails now is asked for again on the next reconnect. */
  async start(): Promise<void> {
    if (!this.client || this.starting || this.stops.length) return;
    const lifetime = ++this.lifetime;
    const alive = () => lifetime === this.lifetime;
    this.starting = true;
    this.followReadRetry(alive);
    try {
      try {
        const stop = await subscribePageStreams(this.client, {
          onConnection: (connected) => alive() && this.onConnection(connected, alive),
          onCommand: ({ command, text }) => {
            if (!alive()) return;
            if (command === "open" && text === "import") this.openImport();
            if (command === "reset") this.setQuery("");
            if (command === "find" || command === "focusSearch") {
              if (typeof text === "string") this.setQuery(text);
              document.querySelector<HTMLInputElement>(".stash-search")?.focus();
            }
          },
        });
        if (alive()) this.stops.push(stop);
        else stop();
      } catch (error) {
        if (alive()) this.fail(error);
      }
      if (alive() && (await this.followChanges(alive)) && alive()) await this.reload();
    } finally {
      if (alive()) this.starting = false;
    }
  }

  stop(): void {
    ++this.lifetime;
    ++this.generation;
    this.starting = false;
    this.subscribingChanges = false;
    this.refollowQueued = false;
    this.changesUnsupported = false;
    this.changes?.();
    this.changes = undefined;
    this.readRetry?.dispose();
    this.readRetry = undefined;
    this.unwake?.();
    this.unwake = undefined;
    for (const stop of this.stops.splice(0)) stop();
    const hadHidden = this.hidden.size > 0;
    this.hidden.clear();
    if (this.snapshot.busy || hadHidden) {
      const patch: Partial<StashSnapshot> = {};
      if (this.snapshot.busy) patch.busy = false;
      if (hadHidden) patch.groups = this.visible();
      this.set(patch);
    }
  }

  /** The read's retry loop for this lifetime, woken when the page shows again. Kept apart from
   *  `stops`, which say whether the page is following its owner. */
  private followReadRetry(alive: () => boolean): void {
    this.readRetry?.dispose();
    this.unwake?.();
    const retry = new AutoRetryLoop(() => {
      if (alive()) void this.reload();
    });
    this.readRetry = retry;
    this.unwake = subscribePageVisibilityWake(() => retry.wake());
  }

  /** Subscribes to `stash-changed` unless it already is; true when the page may read (subscribed,
   * or an owner without the stream). A failure shows the disconnected state; the next reconnect
   * asks again. */
  private async followChanges(alive: () => boolean): Promise<boolean> {
    if (!this.client) return false;
    if (this.changes || this.changesUnsupported) return true;
    if (this.subscribingChanges) {
      this.refollowQueued = true;
      return false;
    }
    this.subscribingChanges = true;
    const epoch = this.linkEpoch;
    try {
      const stop = await this.client.subscribe(StashOps.changed, () => alive() && void this.reload());
      if (!alive()) {
        stop();
        return false;
      }
      // The link went down and came back while this was pending: the queued follow asks again.
      if (epoch !== this.linkEpoch) {
        stop();
        return false;
      }
      this.changes = stop;
      return true;
    } catch (error) {
      if (!alive() || epoch !== this.linkEpoch) return false;
      // An owner without the change stream still answers reads.
      if (isPageError(error) && error.code === "cmux.protocol.unknown_op") {
        this.changesUnsupported = true;
        return true;
      }
      this.set({ connection: "disconnected", loading: false });
      return false;
    } finally {
      if (alive()) {
        this.subscribingChanges = false;
        // A reconnect that came while this was pending asked for a fresh stream; if this one
        // failed (or belonged to the lost link), nothing else would ask again.
        if (this.refollowQueued) {
          this.refollowQueued = false;
          queueMicrotask(() => this.refollow(alive));
        }
      }
    }
  }

  /** Follows the changes, then re-reads. */
  private refollow(alive: () => boolean): void {
    if (!alive()) return;
    void (async () => {
      if ((await this.followChanges(alive)) && alive()) await this.reload();
    })();
  }

  /** Down shows the disconnected state; back up (or up with no change stream yet) follows the
   * changes again, then re-reads. */
  private onConnection(connected: boolean, alive: () => boolean): void {
    if (!connected) {
      this.set({ connection: "disconnected", loading: false });
      return;
    }
    const wasDown = this.snapshot.connection === "disconnected";
    if (!wasDown && (this.changes || this.changesUnsupported || this.subscribingChanges || this.starting)) return;
    if (wasDown) {
      this.linkEpoch += 1;
      // The owner may have been replaced (an upgraded daemon): ask for the change stream again
      // even when the old one did not have it.
      this.changesUnsupported = false;
      // The old stream ended with the link; ask for a fresh one.
      this.changes?.();
      this.changes = undefined;
      this.set({ connection: "connecting" });
    }
    this.refollow(alive);
  }

  /** Reads the stashes again; a slower older reply never replaces a newer one. */
  async reload(): Promise<void> {
    if (!this.client) return;
    const generation = ++this.generation;
    try {
      const records = await this.client.call<StashRecord[]>(StashOps.list, {});
      if (generation !== this.generation) return;
      // Unchanged members keep their objects, so the page's memoized rows draw only the changed ones.
      const normalizedRecords: StashGroup[] = [];
      if (records) {
        for (let i = 0; i < records.length; i += 1) normalizedRecords.push(normalized(records[i]!));
      }
      this.loaded = keepUnchanged(this.loaded, normalizedRecords);
      this.readRetry?.succeed();
      const clearRead = this.noticeIsRead;
      this.noticeIsRead = false;
      this.set(
        clearRead
          ? { notice: undefined, groups: this.visible(), loading: false, connection: "connected" }
          : { groups: this.visible(), loading: false, connection: "connected" },
      );
    } catch (error) {
      if (generation !== this.generation) return;
      this.fail(error);
      this.noticeIsRead = true;
      this.set({ loading: false });
      if (!(isPageError(error) && error.code === LINK_CLOSED)) this.readRetry?.fail();
    }
  }

  setQuery(query: string): void {
    if (query !== this.snapshot.query) this.set({ query });
  }

  openImport(): void {
    if (!this.snapshot.importOpen) this.set({ importOpen: true });
  }

  closeImport(): void {
    this.set({ importOpen: false, importText: "" });
  }

  setImportText(importText: string): void {
    this.set({ importText });
  }

  /** Imports the pasted OneTab text. The box closes once pages were imported; with none it stays
   * open with the notice. */
  async importPasted(): Promise<void> {
    const groups = parseOneTab(this.snapshot.importText);
    if (!groups.length) {
      this.set({ notice: { kind: "nothingToImport" } });
      return;
    }
    await this.run(async (client) => {
      // A mutation: the daemon refuses one without a key; a fresh key per paste, so a resend of
      // this import applies once and a second paste imports again.
      const reply = await client.call<StashMutation<StashImported>>(StashOps.import, {
        source: "onetab",
        groups,
        idempotency_key: this.newKey(),
      });
      const imported = Number(reply?.value?.imported_tabs ?? 0);
      const skipped = Number(reply?.value?.skipped_tabs ?? 0);
      this.set({ notice: { kind: "imported", imported, skipped } });
      if (imported > 0) this.closeImport();
    });
  }

  /** Restore All and Restore in New Workspace (`members` absent: the group's), or a row's click.
   * The members always go by id: an absent list means the daemon's whole stash, which would also
   * reopen a member whose delete still waits on its Undo toast. */
  restore(group: StashGroup, members: StashMember[] = group.members, newWorkspace = false): Promise<void> {
    if (this.hidden.has(group.id)) return Promise.resolve();
    const memberIds: string[] = [];
    for (let i = 0; i < members.length; i += 1) {
      const member = members[i]!;
      if (!this.hidden.has(memberKey(group.id, member.id))) memberIds.push(member.id);
    }
    if (memberIds.length === 0) return Promise.resolve();
    return this.run((client) =>
      client.call(StashOps.restore, {
        stash: group.id,
        members: memberIds,
        new_workspace: newWorkspace,
      }),
    );
  }

  /** Delete Group (`member` absent) or a row's Delete: hidden at once while the app's Undo toast is
   * up; back when the person pressed Undo or the delete failed. */
  async delete(group: StashGroup, member?: StashMember): Promise<void> {
    if (!this.client) return;
    const lifetime = this.lifetime;
    const key = member ? memberKey(group.id, member.id) : group.id;
    this.hidden.add(key);
    this.set({ groups: this.visible() });
    try {
      const reply = await this.client.call<StashDeleted>(
        StashOps.delete,
        member ? { stash: group.id, members: [member.id] } : { stash: group.id },
      );
      if (lifetime !== this.lifetime) return;
      this.hidden.delete(key);
      if (reply?.deleted) await this.reload();
      else this.set({ groups: this.visible() });
    } catch (error) {
      if (lifetime !== this.lifetime) return;
      this.hidden.delete(key);
      this.fail(error);
      this.set({ groups: this.visible() });
    }
  }

  private visible(): StashGroup[] {
    return visibleGroups(this.loaded, this.hidden);
  }

  /** Runs one op with the page's controls off, then reads the stashes again. */
  private async run(op: (client: PageClient) => Promise<unknown>): Promise<void> {
    if (!this.client || this.snapshot.busy) return;
    const lifetime = this.lifetime;
    this.set(this.snapshot.notice?.kind === "error" ? { busy: true, notice: undefined } : { busy: true });
    try {
      await op(this.client);
    } catch (error) {
      if (lifetime === this.lifetime) this.fail(error);
    }
    if (lifetime !== this.lifetime) return;
    await this.reload();
    this.set({ busy: false });
  }

  private fail(error: unknown): void {
    const message = userMessage(error);
    this.noticeIsRead = false;
    this.set({ notice: { kind: "error", message } });
  }

  private set(patch: Partial<StashSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    for (const listener of this.listeners) listener();
  }
}
