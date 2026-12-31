// Channels Home view state: inbox rows, the selected conversation's message window, open thread, typing.
// Data comes from the host's `cmux.home.*` ops over the owners native Home reads; the page keeps a
// bounded window (WINDOW messages, PAGE older on demand) and refetches on a gap. Writes carry an
// idempotency key; the owner's event is what shows them.
import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageHidden } from "../../ui/visibleInterval";
import { isPageError, type PageClient } from "../shared/pageClient";
import { userMessage } from "../shared/userMessage";
import { subscribePageStreams } from "../shared/pageStreams";
import { AttachmentService, messageGroups } from "./attachmentService";
import { INLINE_TEXT_BYTES } from "./textUpload";
import { AvatarService } from "./avatars";
import { DraftBook, type HomeDraft } from "./drafts";
import { hashLink, keepUnchanged, mergeMessages, parseConversationLink, threadOf } from "./model";
import { conversationHash, hashConversation, setHash } from "./panes";
import { LiveBook } from "./live";
import { readDetail } from "./presentation";
import { RunBook } from "./runs";
import { ScheduledBook } from "./scheduled";
import { HomeSheets } from "./sheets";
import { fixtureRank, type PaletteRankReply, type PaletteRankRequest } from "./paletteRank";
import { ChiefWorkStore } from "./ChiefWorkStore";
import {
  HomeOps,
  type HomeAttachment,
  type HomeAttachmentSupport,
  type HomeConversation,
  type HomeEventBatch,
  type HomeHistory,
  type HomeInbox,
  type HomeLiveFrame,
  type HomeLiveSnapshot,
  type HomeMarkUnreadRequest,
  type HomeMessage,
  type HomePage,
  type HomeParticipant,
  type HomePinRequest,
  type HomeResolvedLink,
  type HomeRun,
  type HomeRunList,
  type HomeRunPage,
  type HomeRunStep,
  type HomeThreadPage,
  type HomeThreadStats,
  type HomeThreadStatus,
  type HomeThreadUpdate,
} from "./types";

export const PAGE = 100;
/** Most pages a link loads to reach its message. */
const LINK_PAGES = 20;
/** Timeline messages an opened conversation pages back to (about a screen): a Chief answers in
 * threads, so the newest page can be all undrawn replies, and no scroll loads older ones (#25570). */
const FILL_TOP_LEVEL = 30;
export const WINDOW = 1500;
/** Conversations whose newest page stays in memory (``RecentPages``). */
export const RECENT_PAGES = 8;

export type Connection = "connecting" | "online" | "offline";

/** The open thread as `cmux.home.thread` returned it, kept current by events. Absent on a host
 * without the read: the panel shows the window's replies. */
export interface ThreadView {
  root: string;
  /** The root and the loaded replies, ascending by seq. */
  messages: readonly HomeMessage[];
  /** More replies follow the last loaded one. */
  hasMore: boolean;
  loading: boolean;
}

/** A message I sent that the owner has not shown yet: shown at once as sending; the owner's event
 * with the same client message id replaces it. A failed send stays marked until retried (same
 * idempotency key) or discarded. */
export interface PendingSend {
  key: string;
  conversation: string;
  text: string;
  /** Files the message names, already stored by the owner. */
  attachments?: readonly HomeAttachment[];
  /** Messages of one send split past the owner's parts per message share this id and go in order
   * (`HomeChannelsStore.retry`). */
  chain?: string;
  threadRoot?: string;
  replyTo?: string;
  createdAt: number;
  failed: boolean;
  /** The app refused to keep it across a quit (too large). */
  unkept?: boolean;
}

/** Pending sends that outlive one store: a send that failed on the old connection keeps its
 * "Not sent" row and Retry in the store made on reconnect. */
export class PendingCarry {
  private list: readonly PendingSend[] = [];
  /** The store that shows these: a restore reaches it. */
  private showing: ((entries: readonly PendingSend[]) => void) | undefined;

  get entries(): readonly PendingSend[] {
    return this.list;
  }

  set entries(entries: readonly PendingSend[]) {
    if (entries === this.list) return;
    this.list = entries;
    this.changed(entries);
  }

  /** The entries changed: a durable carry keeps them. */
  protected changed(_entries: readonly PendingSend[]): void {}

  /** The page's latest store, showing the entries. */
  show(store: (entries: readonly PendingSend[]) => void): void {
    this.showing = store;
  }

  /** Changes the entries from outside a store (a durable carry's refusal) and shows them. */
  protected replace(entries: readonly PendingSend[]): void {
    this.entries = entries;
    this.showing?.(this.list);
  }

  /** Sends kept from before (a relaunch) go first, not sent, with Retry; their kept idempotency keys
   * mean a retry never sends twice. */
  restore(kept: readonly PendingSend[]): void {
    if (kept.length === 0) return;
    const known = new Set<string>();
    for (let i = 0; i < this.list.length; i += 1) known.add(this.list[i]!.key);
    const back: PendingSend[] = [];
    for (let i = 0; i < kept.length; i += 1) {
      const entry = kept[i]!;
      if (!known.has(entry.key)) back.push({ ...entry, failed: true });
    }
    if (back.length === 0) return;
    this.replace([...back, ...this.list]);
  }
}

export interface HomeSnapshot {
  connection: Connection;
  loading: boolean;
  me?: HomeParticipant;
  conversations: ReadonlyMap<string, HomeConversation>;
  selected?: string;
  /** The open conversation's window, ascending by seq. */
  messages: readonly HomeMessage[];
  /** Older messages exist before the window's first seq. */
  hasOlder: boolean;
  loadingOlder: boolean;
  thread?: string;
  /** The open thread's owner read (root and reply pages loaded). */
  threadView?: ThreadView;
  /** Owner stats of thread roots (pages, history, thread reads), by root id. */
  threadStats: ReadonlyMap<string, HomeThreadStats>;
  /** Participant ids typing in the open conversation. */
  typing: readonly string[];
  /** Participant ids viewing the open conversation (ephemeral). */
  viewing: readonly string[];
  /** What showed as new on open: messages after my read cursor (`after`) through the newest then
   * (`through`). Later arrivals are read live. */
  unseen?: { after: number; through: number };
  /** Threads opened this visit: their new replies are read. */
  threadsSeen: ReadonlySet<string>;
  /** The open conversation's running agent reply, shown until it posts. */
  draft?: HomeDraft;
  /** The message a link opened: scrolled to and marked. */
  highlight?: string;
  /** My sends the owner has not shown yet, oldest first. */
  pending: readonly PendingSend[];
  /** Participants typing or writing a reply, by conversation (all, not only the open one): a Chief's
   * row shows working. */
  activity: ReadonlyMap<string, ReadonlySet<string>>;
  /** The owner keeps my pins and marks (Pin and Mark as Unread only then). */
  inboxState: boolean;
  /** Which owners take files through this host (asked once at start; absent until answered). */
  fileSupport?: HomeAttachmentSupport;
  error?: string;
  /** Why the last Cloud inbox read failed: Cloud rows stay the last good list, retried with backoff
   * (absent: answered, or no Cloud). */
  cloudError?: string;
}

/** First retry of a failed Cloud inbox read, doubled per failure up to the cap. */
export const CLOUD_RETRY_FIRST_MS = 2_000;
export const CLOUD_RETRY_MAX_MS = 60_000;

/** The plain sentence of a failure; the owner's text stays in the error. */
const describe = (error: unknown) => userMessage(error);

export class HomeChannelsStore {
  private snapshot: HomeSnapshot;
  private readonly listeners = new Set<() => void>();
  private stops: Array<() => void> = [];
  private starting?: Promise<void>;
  /** Bumped by `stop`: a `begin` overtaken by teardown undoes its setup and ends. */
  private life = 0;
  /** Between `begin` and `stop`: only a running page reports viewing. */
  private running = false;
  private generation = 0;
  private nextKey = 0;
  /** Read cursor last sent per conversation (one read per new seq). */
  private readonly readSeq = new Map<string, number>();
  private readonly drafts = new DraftBook();
  /** Split sends (`PendingSend.chain`) being delivered now. */
  private readonly chainsInFlight = new Set<string>();
  /** Sends going to the owner now, by key; Cancel Upload aborts one (`cancel`). */
  private readonly inFlight = new Map<string, AbortController>();
  /** Re-uploads a send's files when the owner dropped them (`unknown_attachment`: it collects
   * unnamed uploads after a day); returns the parts to send, or undefined if the bytes are gone.
   * Set by the Messages page (attachmentDrafts.ts `resend`). */
  reupload:
    | ((
        conversation: string,
        parts: readonly HomeAttachment[],
        signal: AbortSignal,
      ) => Promise<readonly HomeAttachment[] | undefined>)
    | undefined;
  /** Agent runs (`cmux.home.runs`, `cmux.home.run`, run events), read by rows via `useRun`. */
  readonly runs = new RunBook();
  /** A Chief's live run text (`chief-live-v1`), read by the run card and typing row. */
  readonly live = new LiveBook();
  /** My Send Later messages in the open conversation (`conversation-scheduled-v1`). */
  readonly scheduled: ScheduledBook;
  /** Runs whose steps are being read (one read per run at a time). */
  private readonly loadingRuns = new Set<string>();
  /** Serializes historical step reads, including those from mounted run cards. */
  private runReadTail: Promise<void> = Promise.resolve();
  /** Runs whose step read failed, with the revision it failed at: retried only after the run
   * changes (no loop on a missing run or an owner without runs). */
  private readonly failedRuns = new Map<string, number>();
  /** Who types per conversation (typing events); activity adds running drafts. */
  private readonly typingBy = new Map<string, Set<string>>();
  private readonly viewingBy = new Map<string, Set<string>>();
  /** Newest page of recently shown conversations: revisiting draws it at once while the page is
   * read again, not a blank transcript. */
  private readonly recent = new RecentPages(RECENT_PAGES, PAGE);

  /** Participants' pictures via this store's client (none without one: initials). */
  readonly avatars: AvatarService | undefined;
  /** Attachment uploads and reads via this store's client (none without one). */
  readonly attachments: AttachmentService | undefined;
  /** The page's sheets (new message, new Chief, invite, archive) and Chief records. */
  readonly sheets: HomeSheets;
  /** The selected Chief's on-demand background work, apart from conversation turn runs. */
  readonly chiefWork: ChiefWorkStore;

  /** `host`: the app's host, if any; it relays the person's click for a Chief's grant and delete. */
  constructor(
    private readonly client: PageClient | null,
    private readonly carry: PendingCarry = new PendingCarry(),
    /** The page's host bridge (the app), or null in a browser; serves hostSelection.ts. */
    readonly host: PageClient | null = null,
  ) {
    this.chiefWork = new ChiefWorkStore(client);
    this.attachments = client ? new AttachmentService(client) : undefined;
    this.avatars = client ? new AvatarService(client) : undefined;
    this.scheduled = new ScheduledBook(client, (error) => this.set({ error: describe(error) }));
    this.sheets = new HomeSheets(client, host, {
      open: async (conversation) => {
        await this.reloadInbox();
        await this.select(conversation);
        // The page shows the conversation the sheet made (the narrow pane follows the hash).
        if (this.routed) setHash(conversationHash(conversation), true);
      },
      fail: (message) => this.set({ error: message }),
    });
    this.snapshot = {
      connection: client ? "connecting" : "offline",
      loading: client !== null,
      conversations: new Map(),
      messages: [],
      hasOlder: false,
      loadingOlder: false,
      typing: [],
      viewing: [],
      threadsSeen: new Set(),
      threadStats: new Map(),
      // A send in flight on the old connection may not have reached the owner: show it failed, with
      // Retry (same idempotency key, never twice).
      pending: carry.entries.map((entry) => ({ ...entry, failed: true })),
      activity: new Map(),
      inboxState: false,
    };
    carry.entries = this.snapshot.pending;
    carry.show((pending) => this.set({ pending }));
  }

  /** Which conversation an inbox read opens when none is open: Chief DM, else newest (Channels page).
   * The Messages page sets its own. */
  pickDefault: (conversations: readonly HomeConversation[]) => string | undefined = defaultSelection;

  getSnapshot = (): HomeSnapshot => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    if (this.listeners.size === 1) void this.start();
    return () => {
      this.listeners.delete(listener);
      if (this.listeners.size === 0) this.stop();
    };
  };

  start(): Promise<void> {
    if (!this.client) return Promise.resolve();
    this.starting ??= this.begin(this.client);
    return this.starting;
  }

  private async begin(client: PageClient): Promise<void> {
    const life = this.life;
    const live = () => life === this.life;
    this.running = true;
    void this.attachments?.support().then((fileSupport) => this.set({ fileSupport }));
    try {
      const [streamsResult, eventsResult] = await Promise.allSettled([
        subscribePageStreams(client, {
          onConnection: (connected) => {
            if (!connected) {
              // The daemon ends a lost connection's viewing; a new one says it again.
              this.viewingSent = undefined;
              this.set({ connection: "offline" });
            } else if (this.snapshot.connection === "offline") void this.reloadInbox();
          },
        }),
        (async () => client.subscribe<HomeEventBatch>(HomeOps.events, (batch) => this.apply(batch)))(),
      ]);
      const streams = streamsResult.status === "fulfilled" ? streamsResult.value : undefined;
      const events = eventsResult.status === "fulfilled" ? eventsResult.value : undefined;
      if (!live()) {
        streams?.();
        events?.();
        return;
      }
      if (streams) this.stops.push(streams);
      if (events) this.stops.push(events);
      if (streamsResult.status === "rejected") throw streamsResult.reason;
      if (eventsResult.status === "rejected") throw eventsResult.reason;
      // New and Edit Chief pages cover the conversation: not viewed while open.
      let covered = this.chiefPageOpen();
      const sheetChanged = () => {
        if (covered === this.chiefPageOpen()) return;
        covered = !covered;
        this.syncViewing();
      };
      this.stops.push(this.sheets.subscribe(sheetChanged));
      // Replies that arrived while hidden are read once visible.
      this.stops.push(
        subscribePageVisibilityWake(() => {
          if (!isPageHidden()) this.readOpen();
          this.syncViewing();
        }),
      );
      // A closing page stops viewing (the daemon also ends it on close).
      if (typeof window !== "undefined") {
        const hidden = () => this.syncViewing(false);
        window.addEventListener("pagehide", hidden);
        this.stops.push(() => window.removeEventListener("pagehide", hidden));
      }
    } catch (error) {
      if (!live()) return;
      this.set({ error: describe(error), loading: false });
    }
    await this.reloadInbox();
    if (!live()) return;
    void this.sheets.start();
    this.followHash();
  }

  /** Opens the hash link (`#/conversation/<id>[/message/<id>]`) now and on every change, so a host
   * (Messages Home switch, pasted URL) can open at one message. */
  private followHash(): void {
    if (typeof window === "undefined") return;
    const open = () => {
      // A sheet route (routes.ts) opens its sheet over the open conversation.
      if (this.sheets.follow(window.location.hash)) return;
      // A known conversation opens at once (no link read: Cloud links have no resolver yet); message
      // links and unknown conversations are resolved.
      const known = hashConversation(window.location.hash);
      if (known && this.snapshot.conversations.has(known)) {
        // Already opened by the page (a row click records the hash after selecting).
        if (known !== this.snapshot.selected) void this.select(known);
        return;
      }
      const link = hashLink(window.location.hash);
      if (link) void this.openLink(link);
    };
    window.addEventListener("hashchange", open);
    this.stops.push(() => window.removeEventListener("hashchange", open));
    open();
  }

  /** Opens a conversation or message link (`cmux://conversation/<id>[/message/<id>]`): conversation,
   * the message's thread, message marked. Resolves true when opened. */
  async openLink(url: string): Promise<boolean> {
    if (!this.client) return false;
    let link: HomeResolvedLink;
    try {
      link = await this.client.call<HomeResolvedLink>(HomeOps.resolveLink, { url });
    } catch (error) {
      // No resolver (Cloud conversation, G4) or older daemon: a known conversation opens at the message
      // from its own pages (the Messages view's switch hands off this way). Other refusals of a local
      // link (deleted message) stay errors.
      const known = parseConversationLink(url);
      const listed = known ? this.snapshot.conversations.get(known.conversation) : undefined;
      const noResolver = isPageError(error) && error.code === "cmux.protocol.unknown_op";
      if (known && listed && (listed.owner === "cloud" || noResolver)) return this.openKnown(known);
      this.set({ error: describe(error) });
      return false;
    }
    try {
      if (!this.snapshot.conversations.has(link.conversation)) await this.reloadInbox();
      await this.select(link.conversation);
      const target = link.message;
      // A pre-threads reply has no owner root: show it in its reply_to thread.
      const root = link.threadRoot ?? (target ? threadOf(target) : undefined);
      if (target && root) await this.pageThreadTo(root, target.id);
      else if (target) await this.pageTimelineTo(link.conversation, target.id);
      this.set({ highlight: target?.id });
      return true;
    } catch (error) {
      this.set({ error: describe(error) });
      return false;
    }
  }

  /** Opens a known conversation at a message without the link read: pages the timeline until it
   * shows, then its thread if a reply. */
  private async openKnown(link: { conversation: string; message?: string }): Promise<boolean> {
    try {
      await this.select(link.conversation);
      const id = link.message;
      if (id) {
        await this.pageTimelineTo(link.conversation, id);
        const found = this.snapshot.messages.find((message) => message.id === id);
        const root = found ? threadOf(found) : undefined;
        if (root) await this.pageThreadTo(root, id);
        this.set({ highlight: found ? id : undefined });
      }
      return true;
    } catch (error) {
      this.set({ error: describe(error) });
      return false;
    }
  }

  private async pageThreadTo(root: string, id: string): Promise<void> {
    await this.openThread(root);
    await this.pageTo(
      () => this.snapshot.threadView?.messages,
      id,
      async () => {
        const view = this.snapshot.threadView;
        if (!view?.hasMore || view.root !== root) return false;
        await this.loadThread(root, view.messages.at(-1)?.seq ?? 0);
        return true;
      },
    );
  }

  private async pageTimelineTo(conversation: string, id: string): Promise<void> {
    await this.pageTo(
      () => this.snapshot.messages,
      id,
      async () => {
        if (!this.snapshot.hasOlder || this.snapshot.selected !== conversation) return false;
        await this.loadOlder();
        return true;
      },
    );
  }

  /** Loads pages (at most LINK_PAGES) until message `id` is in `loaded()`. */
  private async pageTo(
    loaded: () => readonly HomeMessage[] | undefined,
    id: string,
    more: () => Promise<boolean>,
  ): Promise<void> {
    for (let page = 0; page < LINK_PAGES; page += 1) {
      if (loaded()?.some((message) => message.id === id)) return;
      if (!(await more())) return;
    }
  }

  /** Pending Cloud inbox read retry, and the wait before the next. */
  private cloudRetry: ReturnType<typeof setTimeout> | undefined;
  private cloudRetryMs = CLOUD_RETRY_FIRST_MS;

  /** After a failed Cloud read, retries: 2 s doubling to 1 min. An answer or stopped page resets to 2 s. */
  private retryCloud(failed: boolean): void {
    clearTimeout(this.cloudRetry);
    this.cloudRetry = undefined;
    if (!failed || !this.running) {
      this.cloudRetryMs = CLOUD_RETRY_FIRST_MS;
      return;
    }
    const wait = this.cloudRetryMs;
    this.cloudRetryMs = Math.min(wait * 2, CLOUD_RETRY_MAX_MS);
    const life = this.life;
    this.cloudRetry = setTimeout(() => {
      this.cloudRetry = undefined;
      if (life === this.life) void this.reloadInbox();
    }, wait);
  }

  private stop(): void {
    clearTimeout(this.cloudRetry);
    this.cloudRetry = undefined;
    this.cloudRetryMs = CLOUD_RETRY_FIRST_MS;
    this.life++;
    this.chiefWork.select(undefined);
    this.running = false;
    this.syncViewing();
    for (const stop of this.stops) stop();
    this.stops = [];
    this.starting = undefined;
  }

  /** Ranks Cmd-K palette rows (`cmux.home.paletteRank`); offline, the fixture ranker. */
  readonly rankPalette = (request: PaletteRankRequest): Promise<PaletteRankReply> =>
    this.client
      ? this.client.call<PaletteRankReply>(HomeOps.paletteRank, request)
      : Promise.resolve(fixtureRank(request));

  async reloadInbox(): Promise<void> {
    if (!this.client) return;
    try {
      const inbox = await this.client.call<HomeInbox>(HomeOps.inbox, {});
      // Conversations the reply did not change keep their objects (rows keep).
      const listed = keepUnchanged(this.snapshot.conversations, inbox.conversations);
      const conversations = new Map<string, HomeConversation>();
      for (let i = 0; i < listed.length; i += 1) {
        const c = listed[i]!;
        conversations.set(c.id, c);
      }
      const selected =
        this.snapshot.selected && conversations.has(this.snapshot.selected)
          ? this.snapshot.selected
          : this.pickDefault(inbox.conversations);
      this.set({
        me: inbox.me,
        conversations,
        connection: "online",
        loading: false,
        error: undefined,
        inboxState: inbox.inboxState === true,
        cloudError: inbox.cloudError,
      });
      this.retryCloud(inbox.cloudError !== undefined);
      // The open conversation's owner is known now (a reconnect resends viewing); an open row the list
      // dropped is no longer viewed, even with nothing to open instead.
      this.syncViewing();
      if (selected && selected !== this.snapshot.selected) await this.select(selected, false);
      else if (selected) await this.reloadPage(selected);
    } catch (error) {
      this.set({ error: describe(error), loading: false });
    }
  }

  /** Opens a conversation: newest page, then marks it read. */
  async select(id: string, opened = true): Promise<void> {
    // Page already read: nothing to do (unless still showing a revisit's kept copy).
    const { messages } = this.snapshot;
    if (id === this.snapshot.selected && messages.length > 0 && !messages.some((m) => this.recent.seeded(m))) return;
    // Opening a conversation marked unread clears the mark (not the page's own first pick at load).
    if (opened && this.snapshot.conversations.get(id)?.markedUnread) void this.setMarkedUnread(id, false);
    const left = this.snapshot.selected;
    if (left && left !== id) this.recent.keep(left, this.snapshot.messages);
    this.set({
      selected: id,
      // Show what it showed last time until its page answers (`reloadPage` then replaces it).
      messages: this.recent.seed(id),
      hasOlder: false,
      thread: undefined,
      threadView: undefined,
      threadStats: new Map(),
      typing: [],
      viewing: [...(this.viewingBy.get(id) ?? [])],
      unseen: undefined,
      threadsSeen: new Set(),
      draft: this.drafts.draft(id),
      highlight: undefined,
    });
    this.scheduled.watch(id);
    this.syncViewing();
    await this.reloadPage(id);
  }

  private async reloadPage(id: string): Promise<void> {
    if (!this.client) return;
    const generation = ++this.generation;
    this.failedRuns.clear();
    try {
      const page = await this.client.call<HomePage>(HomeOps.page, { conversation: id, tail: PAGE });
      if (generation !== this.generation || this.snapshot.selected !== id) return;
      const conversations = new Map(this.snapshot.conversations).set(id, page.conversation);
      // Keep messages merged by events while the page was in flight, and older pages already read;
      // the snapshot wins unless the event copy was edited later. Kept messages ending before the page
      // starts (a reconnect) would leave a hole no older page fills, so the window starts at the page (#25570).
      const kept = joining(
        this.snapshot.messages.filter((m) => m.conversation === id && !this.recent.seeded(m)),
        page.messages[0]?.seq,
      );
      this.recent.release();
      let fresh: HomeMessage[];
      if (kept.length === 0) {
        fresh = page.messages;
      } else {
        const keptBySeq = new Map<number, HomeMessage>();
        for (let i = 0; i < kept.length; i += 1) {
          const item = kept[i]!;
          if (!keptBySeq.has(item.seq)) keptBySeq.set(item.seq, item);
        }
        fresh = page.messages.map((m) => {
          const event = keptBySeq.get(m.seq);
          return event && (event.editedAt ?? 0) > (m.editedAt ?? 0) ? event : m;
        });
      }
      const messages = mergeMessages(kept, fresh, WINDOW);
      const unseen = this.snapshot.unseen ?? {
        after: page.conversation.lastSeq - page.conversation.unread,
        through: page.conversation.lastSeq,
      };
      // A reply that arrived with this page (gap, large batch, not an event) ends its draft.
      const live = this.drafts.draft(id);
      const reply = live && messages.find((m) => m.clientMessageId === live.turn && m.author === live.participant);
      if (reply) this.drafts.posted(reply);
      if (reply) this.set({ activity: this.currentActivity() });
      this.set({
        conversations,
        messages,
        pending: this.settled(messages) ?? this.snapshot.pending,
        hasOlder: (messages[0]?.seq ?? 1) > 1,
        unseen,
        draft: this.drafts.draft(id),
        threadStats: withStats(this.snapshot.threadStats, page.threads),
      });
      this.runs.noteMessages(messages);
      void this.loadRuns(id, messages, true);
      void this.loadLive(id);
      if (this.readsItself()) this.markRead(page.conversation, messages.at(-1)?.seq ?? 0);
    } catch (error) {
      if (generation === this.generation) this.set({ error: describe(error) });
      return;
    }
    await this.fillTimeline(id, generation);
  }

  /** Pages older history (at most LINK_PAGES) until FILL_TOP_LEVEL timeline messages show or the
   * conversation's start is in. */
  private async fillTimeline(id: string, generation: number): Promise<void> {
    const life = this.life;
    for (let page = 0; page < LINK_PAGES; page += 1) {
      const { selected, messages, hasOlder } = this.snapshot;
      if (generation !== this.generation || life !== this.life || selected !== id || !hasOlder) return;
      let topLevel = 0;
      for (let i = 0; i < messages.length; i += 1) {
        if (!threadOf(messages[i]!)) {
          topLevel += 1;
          if (topLevel >= FILL_TOP_LEVEL) return;
        }
      }
      const before = messages[0]?.seq;
      await this.loadOlder();
      if (this.snapshot.messages[0]?.seq === before) return;
    }
  }

  /** One older page before the window (scrolling to the top). */
  async loadOlder(): Promise<void> {
    const { selected, messages, hasOlder, loadingOlder } = this.snapshot;
    if (!this.client || !selected || !hasOlder || loadingOlder) return;
    const before = messages[0]?.seq ?? 1;
    const generation = this.generation;
    const life = this.life;
    this.set({ loadingOlder: true });
    try {
      if (this.life !== life) return;
      const older = await this.client.call<HomeHistory>(HomeOps.history, {
        conversation: selected,
        beforeSeq: before,
        limit: PAGE,
      });
      // A reload since (reconnect) may have moved the window: this page goes before the old one.
      if (this.snapshot.selected !== selected || this.generation !== generation || this.life !== life) return;
      if ((this.snapshot.messages[0]?.seq ?? 1) !== before) return;
      const merged = mergeMessages(this.snapshot.messages, older.messages, this.snapshot.messages.length + PAGE);
      this.set({
        messages: merged,
        hasOlder: older.messages.length === PAGE && (merged[0]?.seq ?? 1) > 1,
        threadStats: withStats(this.snapshot.threadStats, older.threads),
      });
      this.runs.noteMessages(older.messages);
      void this.loadRuns(selected, older.messages, false);
    } catch (error) {
      this.set({ error: describe(error) });
    } finally {
      this.set({ loadingOlder: false });
    }
  }

  /** Opens or closes a thread; resolves when its first replies load. */
  openThread(root: string | undefined): Promise<void> {
    const threadView = root ? { root, messages: [], hasMore: false, loading: true } : undefined;
    if (!root || this.snapshot.threadsSeen.has(root)) this.set({ thread: root, threadView });
    else this.set({ thread: root, threadView, threadsSeen: new Set(this.snapshot.threadsSeen).add(root) });
    return root ? this.loadThread(root, 0) : Promise.resolve();
  }

  /** Next page of the open thread's replies. */
  loadMoreReplies(): void {
    const view = this.snapshot.threadView;
    if (!view || view.loading || !view.hasMore) return;
    this.set({ threadView: { ...view, loading: true } });
    void this.loadThread(view.root, view.messages.at(-1)?.seq ?? 0);
  }

  private async loadThread(root: string, afterSeq: number): Promise<void> {
    const conversation = this.snapshot.selected;
    if (!this.client || !conversation) return;
    const current = () => this.snapshot.selected === conversation && this.snapshot.threadView?.root === root;
    try {
      const page = await this.client.call<HomeThreadPage>(HomeOps.thread, {
        conversation,
        root,
        afterSeq,
        limit: PAGE,
      });
      if (!current()) return;
      const view = this.snapshot.threadView!;
      const messages = mergeMessages(view.messages, [page.root, ...page.replies], Number.MAX_SAFE_INTEGER);
      this.runs.noteMessages(messages);
      void this.loadRuns(conversation, messages, false);
      this.set({
        threadView: { root, messages, hasMore: page.hasMore, loading: false },
        threadStats: withStats(this.snapshot.threadStats, [page.thread]),
      });
    } catch (error) {
      if (!current()) return;
      // A host without the read: the panel shows the window's replies (no view).
      const unknown = isPageError(error) && error.code === "cmux.protocol.unknown_op";
      this.set({ threadView: undefined, ...(unknown ? {} : { error: describe(error) }) });
    }
  }

  /** Sends text to the open conversation, or in the open thread as a reply to `parent` (root or any
   * reply). Optimistic: shows at once as pending, the composer clears, the owner's event replaces it.
   * Files beyond the owner's parts per message go as several messages in order (`messageGroups`),
   * each with its own pending row and idempotency key. Resolves false only if nothing was sent. */
  async send(
    text: string,
    thread?: string,
    parent?: string,
    attachments?: readonly HomeAttachment[],
  ): Promise<boolean> {
    const conversation = this.snapshot.selected;
    const trimmed = text.trim();
    if (!this.client || !conversation || (!trimmed && !attachments?.length)) return false;
    const createdAt = Date.now();
    const groups = messageGroups(trimmed, attachments ?? []);
    const keys = groups.map(() => this.key("send"));
    const chain = groups.length > 1 ? keys[0] : undefined;
    const sends = groups.map((group, index): PendingSend => ({
      key: keys[index]!,
      ...(chain ? { chain } : {}),
      conversation,
      text: group.text,
      createdAt,
      failed: false,
      ...(group.files.length ? { attachments: group.files } : {}),
      ...(thread ? { threadRoot: thread } : {}),
      ...(parent ? { replyTo: parent } : {}),
    }));
    this.set({ pending: [...this.snapshot.pending, ...sends] });
    void this.deliverInOrder(sends);
    return true;
  }

  /** Delivers one send's messages strictly in order. The first failure stops it: it and the rest show
   * "Not sent" (held); Retry of any resumes from the earliest (`retry`). */
  private async deliverInOrder(sends: readonly PendingSend[]): Promise<void> {
    const chain = sends[0]?.chain;
    if (chain) this.chainsInFlight.add(chain);
    try {
      for (const [index, pending] of sends.entries()) {
        if (await this.deliver(pending)) continue;
        if (index + 1 < sends.length) {
          const held = new Set<string>();
          for (let j = index + 1; j < sends.length; j += 1) held.add(sends[j]!.key);
          this.set({
            pending: this.snapshot.pending.map((entry) => (held.has(entry.key) ? { ...entry, failed: true } : entry)),
          });
        }
        return;
      }
    } finally {
      if (chain) this.chainsInFlight.delete(chain);
    }
  }

  /** Resends a failed pending message with its own idempotency key (never twice). In a split send it
   * resends with the other failed ones from the earliest, in order; a chain already going is left
   * alone. The chain id rides on the pending row, so this holds after a reconnect. */
  retry(key: string): void {
    const pending = this.snapshot.pending.find((entry) => entry.key === key);
    if (!pending) return;
    if (pending.chain) return this.resumeChain(pending.chain);
    const again = { ...pending, failed: false };
    this.set({ pending: this.snapshot.pending.map((entry) => (entry.key === key ? again : entry)) });
    void this.deliver(again);
  }

  /** Sends another sender made (the app's unanswered first New Message send) become this page's:
   * not sent, with Retry under their own keys (never twice). */
  adoptPending(sends: readonly PendingSend[]): void {
    this.carry.restore(sends);
  }

  /** Drops a pending message; the rest of its send held behind it goes on. */
  discard(key: string): void {
    const pending = this.snapshot.pending.find((entry) => entry.key === key);
    this.set({ pending: this.snapshot.pending.filter((entry) => entry.key !== key) });
    if (pending?.chain) this.resumeChain(pending.chain);
  }

  /** Whether a send still uploads and can be stopped (MessagesLab Cancel Upload, HomeStore
   * `canCancelSend`): it is going and has files or long enough text. */
  canCancel(key: string): boolean {
    if (!this.inFlight.has(key)) return false;
    const pending = this.snapshot.pending.find((entry) => entry.key === key);
    return (
      !!pending && !pending.failed && (!!pending.attachments?.length || pending.text.length > INLINE_TEXT_BYTES / 3)
    );
  }

  /** Cancel Upload: stops a going send (upload and call) and drops its row. */
  cancel(key: string): void {
    const going = this.inFlight.get(key);
    if (!going) return;
    this.inFlight.delete(key);
    going.abort();
    this.discard(key);
  }

  /** Redelivers split send `chain`'s failed messages in order, unless already going. */
  private resumeChain(chain: string): void {
    if (this.chainsInFlight.has(chain)) return;
    const sends: PendingSend[] = [];
    const sendsByKey = new Map<string, PendingSend>();
    for (let i = 0; i < this.snapshot.pending.length; i += 1) {
      const entry = this.snapshot.pending[i]!;
      if (entry.chain === chain && entry.failed) {
        const next = { ...entry, failed: false };
        sends.push(next);
        sendsByKey.set(next.key, next);
      }
    }
    if (sends.length === 0) return;
    this.set({
      pending: this.snapshot.pending.map((entry) => sendsByKey.get(entry.key) ?? entry),
    });
    void this.deliverInOrder(sends);
  }

  /** Resolves true when the owner took it. */
  private async deliver(pending: PendingSend, resent = false): Promise<boolean> {
    if (!this.client) return false;
    const controller = new AbortController();
    this.inFlight.set(pending.key, controller);
    try {
      return await this.deliverOnce(pending, resent, controller.signal);
    } finally {
      // Its key may have changed (a resend after `unknown_attachment`).
      for (const [key, going] of this.inFlight) if (going === controller) this.inFlight.delete(key);
    }
  }

  private async deliverOnce(pending: PendingSend, resent: boolean, signal: AbortSignal): Promise<boolean> {
    if (!this.client) return false;
    try {
      await this.client.call(
        HomeOps.send,
        {
          conversation: pending.conversation,
          text: pending.text,
          attachments: pending.attachments,
          threadRoot: pending.threadRoot,
          replyTo: pending.replyTo,
          idempotencyKey: pending.key,
        },
        { signal },
      );
      // The owner's event may have come first (or a retry replayed a message already in the window):
      // settle from what the page holds.
      const held = [...this.snapshot.messages, ...(this.snapshot.threadView?.messages ?? [])];
      const left = this.settled(held);
      if (left) this.set({ pending: left });
      return true;
    } catch (error) {
      // Gone already: the owner's event settled it (answer lost) or it was discarded.
      if (!this.snapshot.pending.some((entry) => entry.key === pending.key)) return true;
      // The owner dropped the file (swept after a day): re-upload, then resend.
      const reupload = this.reupload;
      if (!resent && reupload && pending.attachments?.length && unknownAttachment(error)) {
        const parts = await reupload(pending.conversation, pending.attachments, signal).catch(() => undefined);
        if (parts && this.snapshot.pending.some((entry) => entry.key === pending.key)) {
          // The owner keeps its refusal under the send's key (cloud's ledger answers repeats from it),
          // so the resend uses a new key in the same place (HomeStore `uploadAgainAfterSweep`). An uncertain outcome keeps its key, so it never goes twice.
          const again = { ...pending, key: this.key("send"), attachments: parts };
          this.set({ pending: this.snapshot.pending.map((entry) => (entry.key === pending.key ? again : entry)) });
          const going = this.inFlight.get(pending.key);
          if (going) {
            this.inFlight.delete(pending.key);
            this.inFlight.set(again.key, going);
          }
          return this.deliverOnce(again, true, signal);
        }
        if (!this.snapshot.pending.some((entry) => entry.key === pending.key)) return true;
      }
      this.set({
        error: describe(error),
        pending: this.snapshot.pending.map((entry) => (entry.key === pending.key ? { ...entry, failed: true } : entry)),
      });
      return false;
    }
  }

  /** Drops the pending sends these owner messages show (same client message id). */
  private settled(messages: readonly HomeMessage[]): readonly PendingSend[] | undefined {
    if (this.snapshot.pending.length === 0 || messages.length === 0) return undefined;
    const keys = new Set<string>();
    for (let i = 0; i < messages.length; i += 1) {
      const id = messages[i]!.clientMessageId;
      if (id) keys.add(id);
    }
    if (keys.size === 0) return undefined;
    const left: PendingSend[] = [];
    for (let i = 0; i < this.snapshot.pending.length; i += 1) {
      const entry = this.snapshot.pending[i]!;
      if (!keys.has(entry.key)) left.push(entry);
    }
    return left.length === this.snapshot.pending.length ? undefined : left;
  }

  /** Adds my reaction `value`, or removes it if already given. `on` (Messages tapback menu) names the part and tapback: only my reaction on that part counts, and a new one goes there. Without it (Channels), any part counts and a new one goes on part 0. */
  async react(message: HomeMessage, value: string, on?: { partIndex: number; tapback?: string }): Promise<void> {
    if (!this.client) return;
    const mine = message.reactions.find(
      (r) => r.value === value && r.author === this.snapshot.me?.id && (!on || r.partIndex === on.partIndex),
    );
    try {
      await this.client.call(HomeOps.react, {
        conversation: message.conversation,
        message: message.id,
        partIndex: mine?.partIndex ?? on?.partIndex ?? 0,
        value,
        tapback: mine?.tapback ?? on?.tapback,
        remove: mine !== undefined,
        idempotencyKey: this.key("react"),
      });
    } catch (error) {
      this.set({ error: describe(error) });
    }
  }

  /** Replaces my message's text. Resolves true when the owner took it. */
  async edit(message: HomeMessage, text: string): Promise<boolean> {
    const trimmed = text.trim();
    if (!this.client || !trimmed) return false;
    try {
      await this.client.call(HomeOps.edit, {
        conversation: message.conversation,
        message: message.id,
        text: trimmed,
        idempotencyKey: this.key("edit"),
      });
      return true;
    } catch (error) {
      this.set({ error: describe(error) });
      return false;
    }
  }

  /** Sets a thread's title, status or owner (any participant; empty title or owner clears it).
   * The owner answers with the root's message-updated event. Resolves true when the owner took it. */
  async updateThread(
    root: HomeMessage,
    fields: { title?: string; status?: HomeThreadStatus; owner?: string },
  ): Promise<boolean> {
    if (!this.client) return false;
    try {
      await this.client.call(HomeOps.updateThread, {
        conversation: root.conversation,
        root: root.id,
        ...fields,
        idempotencyKey: this.key("thread"),
      } satisfies HomeThreadUpdate);
      return true;
    } catch (error) {
      this.set({ error: describe(error) });
      return false;
    }
  }

  /** Pins or unpins a conversation. Optimistic: the row moves at once (new pin goes last);
   * the owner's change replaces it, a refusal restores the row. Resolves true when the owner took it. */
  async setPinned(id: string, pinned: boolean): Promise<boolean> {
    const before = this.snapshot.conversations.get(id);
    if (!this.client || !before || before.pinned === pinned) return false;
    let last = 0;
    this.snapshot.conversations.forEach((c) => {
      const pos = c.pinPosition ?? 0;
      if (pos > last) last = pos;
    });
    this.patchConversation(
      id,
      pinned ? { pinned, pinPosition: Math.max(Date.now(), last + 1) } : { pinned, pinPosition: undefined },
    );
    try {
      await this.client.call(HomeOps.pin, {
        conversation: id,
        pinned,
        idempotencyKey: this.key("pin"),
      } satisfies HomePinRequest);
      return true;
    } catch (error) {
      // Back, unless the owner's own change came meanwhile.
      if (this.snapshot.conversations.get(id)?.pinned === pinned)
        this.patchConversation(id, { pinned: before.pinned, pinPosition: before.pinPosition });
      this.set({ error: describe(error) });
      return false;
    }
  }

  /** Puts my pinned grid in `order` (Messages list drag or drop): each tile gets a position on the owners' scale (now plus index), pinned, so the order holds across owners. Optimistic; a refusal restores that row. Resolves true when every owner took it. */
  async arrangePinned(order: readonly string[]): Promise<boolean> {
    const client = this.client;
    if (!client) return false;
    let base = Date.now();
    this.snapshot.conversations.forEach((c) => {
      const pos = (c.pinPosition ?? 0) + 1;
      if (pos > base) base = pos;
    });
    const moves: { id: string; before: HomeConversation; position: number }[] = [];
    for (let index = 0; index < order.length; index += 1) {
      const id = order[index]!;
      const before = this.snapshot.conversations.get(id);
      if (before) moves.push({ id, before, position: base + index });
    }
    if (moves.length === 0) return false;
    const conversations = new Map(this.snapshot.conversations);
    for (const { id, before, position } of moves)
      conversations.set(id, { ...before, pinned: true, pinPosition: position });
    this.set({ conversations });
    const results = await Promise.all(
      moves.map(async ({ id, before, position }) => {
        try {
          await client.call(HomeOps.pin, {
            conversation: id,
            pinned: true,
            position,
            idempotencyKey: this.key("pin"),
          } satisfies HomePinRequest);
          return true;
        } catch (error) {
          if (this.snapshot.conversations.get(id)?.pinPosition === position)
            this.patchConversation(id, { pinned: before.pinned, pinPosition: before.pinPosition });
          this.set({ error: describe(error) });
          return false;
        }
      }),
    );
    return results.every(Boolean);
  }

  /** Flags a conversation unread (read cursor stays) or clears the flag. Optimistic, like a pin. */
  async setMarkedUnread(id: string, unread: boolean): Promise<boolean> {
    const before = this.snapshot.conversations.get(id);
    if (!this.client || !before || (before.markedUnread === true) === unread) return false;
    this.patchConversation(id, { markedUnread: unread });
    try {
      await this.client.call(HomeOps.markUnread, {
        conversation: id,
        unread,
        idempotencyKey: this.key("unread"),
      } satisfies HomeMarkUnreadRequest);
      return true;
    } catch (error) {
      if ((this.snapshot.conversations.get(id)?.markedUnread === true) === unread)
        this.patchConversation(id, { markedUnread: before.markedUnread });
      this.set({ error: describe(error) });
      return false;
    }
  }

  /** Mark as Read: my read cursor to the newest message, and my unread mark cleared. */
  markConversationRead(id: string): void {
    const conversation = this.snapshot.conversations.get(id);
    if (!conversation) return;
    if (conversation.markedUnread) void this.setMarkedUnread(id, false);
    this.markRead(conversation, conversation.lastSeq);
  }

  private patchConversation(id: string, patch: Partial<HomeConversation>): void {
    const current = this.snapshot.conversations.get(id);
    if (!current) return;
    const next: HomeConversation = { ...current, ...patch };
    if (next.pinPosition === undefined) delete next.pinPosition;
    if (!next.markedUnread) delete next.markedUnread;
    this.set({ conversations: new Map(this.snapshot.conversations).set(id, next) });
  }

  /** Deletes my message for everyone (the owner keeps a "deleted" row). It shows retracted at once (HomeProjection+Delete); until the owner's echo, every arriving copy stays retracted; a refusal restores it. Resolves true when the owner took it. */
  async retract(message: HomeMessage): Promise<boolean> {
    if (!this.client || message.retracted || this.retracting.has(message.id)) return false;
    this.retracting.add(message.id);
    this.showRetracting();
    try {
      await this.client.call(HomeOps.retract, {
        conversation: message.conversation,
        message: message.id,
        idempotencyKey: this.key("retract"),
      });
      return true;
    } catch (error) {
      // The row returns as the owner has it: the pre-delete copy or a newer one.
      if (this.retracting.delete(message.id)) this.restoreRetracted(message);
      this.set({ error: describe(error) });
      return false;
    }
  }

  /** Messages deleted here whose retraction the owner has not yet echoed. */
  private readonly retracting = new Set<string>();

  /** `messages` with those being deleted shown retracted; a copy the owner retracted leaves the set. */
  private withRetracting(messages: readonly HomeMessage[]): readonly HomeMessage[] {
    if (this.retracting.size === 0) return messages;
    let changed = false;
    const out = messages.map((message) => {
      if (!this.retracting.has(message.id)) return message;
      if (message.retracted) {
        this.retracting.delete(message.id);
        return message;
      }
      changed = true;
      return { ...message, retracted: true, parts: [], reactions: [] };
    });
    return changed ? out : messages;
  }

  private showRetracting(): void {
    const view = this.snapshot.threadView;
    const messages = this.withRetracting(this.snapshot.messages);
    const thread = view && this.withRetracting(view.messages);
    const patch: Partial<HomeSnapshot> = {};
    let hasPatch = false;
    if (messages !== this.snapshot.messages) {
      patch.messages = messages;
      hasPatch = true;
    }
    if (view && thread && thread !== view.messages) {
      patch.threadView = { ...view, messages: thread };
      hasPatch = true;
    }
    if (hasPatch) this.set(patch);
  }

  /** A refused delete: puts `original` back over the retracted copy. */
  private restoreRetracted(original: HomeMessage): void {
    const back = (messages: readonly HomeMessage[]) => {
      let hasTarget = false;
      for (let i = 0; i < messages.length; i += 1) {
        const m = messages[i]!;
        if (m.id === original.id && m.retracted && m.parts.length === 0) {
          hasTarget = true;
          break;
        }
      }
      if (!hasTarget) return messages;
      const out: HomeMessage[] = [];
      for (let i = 0; i < messages.length; i += 1) {
        const m = messages[i]!;
        out.push(m.id === original.id && m.retracted ? original : m);
      }
      return out;
    };
    const view = this.snapshot.threadView;
    const patch: Partial<HomeSnapshot> = { messages: back(this.snapshot.messages) };
    if (view) patch.threadView = { ...view, messages: back(view.messages) };
    this.set(patch);
  }

  dismissError(): void {
    this.set({ error: undefined });
  }

  /** Whether the open conversation is on screen: the narrow page's list pane hides it, and an unseen conversation is not read (unread count stays). */
  private shown = true;
  /** The page's hash names the open conversation (false: the gallery, which owns its window hash). */
  routed = true;

  /** The page reads only what its transcript shows (``readThrough``): the Messages page, whose New Message hides the transcript, as the native transcript read only when showing its newest message in a focused window. */
  readsOnView = false;

  private readsItself(): boolean {
    return this.shown && !this.readsOnView;
  }

  /** The transcript showed `id` through `seq` (``readsOnView``): moves my read cursor there. */
  readThrough(id: string, seq: number): void {
    const conversation = this.snapshot.conversations.get(id);
    if (conversation) this.markRead(conversation, seq);
  }

  setShown(shown: boolean): void {
    if (shown === this.shown) return;
    this.shown = shown;
    if (shown) this.readOpen();
    this.syncViewing();
  }

  /** Whether the New or Edit Chief page covers the conversation. */
  private chiefPageOpen(): boolean {
    const route = this.sheets.getSnapshot().route?.kind;
    return route === "newChief" || route === "editChief";
  }

  /** The Cloud conversation last reported as viewed (cmux.home.view). */
  private viewingSent?: string;
  /** Bumped per change `syncViewing` sends: a late answer applies only to its own attempt. */
  private viewAttempt = 0;

  /** Tells the owner which Cloud conversation is viewed: the open one while page and pane show it, else none (row left the list, page torn down). Only changes go out; local conversations send nothing (no viewing presence). `active` false: the page closes. */
  private syncViewing(active = true): void {
    const { selected } = this.snapshot;
    const visible = !isPageHidden();
    const cloud = selected !== undefined && this.snapshot.conversations.get(selected)?.owner === "cloud";
    const covered = this.chiefPageOpen();
    const want = active && this.running && this.shown && visible && cloud && !covered ? selected : undefined;
    const before = this.viewingSent;
    if (want === before || !this.client) return;
    this.viewingSent = want;
    const attempt = ++this.viewAttempt;
    const view = (conversation: string, viewing: boolean) =>
      this.client?.call<{ sent?: boolean }>(HomeOps.view, { conversation, viewing }).catch(() => undefined);
    if (before) void view(before, false);
    if (want)
      void view(want, true)?.then((answer) => {
        // Subscribe refused: the owner never heard it, so the next show, switch or reconnect resends.
        if (answer?.sent === false && attempt === this.viewAttempt) this.viewingSent = undefined;
      });
  }

  /** Reads the open conversation through its newest loaded message. */
  private readOpen(): void {
    if (!this.readsItself()) return;
    const { selected, messages } = this.snapshot;
    const open = selected ? this.snapshot.conversations.get(selected) : undefined;
    if (open) this.markRead(open, messages.at(-1)?.seq ?? 0);
  }

  /** Moves my read cursor to the newest seen seq, once per new seq. */
  private markRead(conversation: HomeConversation, seen: number): void {
    const seq = Math.max(conversation.lastSeq, seen);
    const cursor = Math.max(conversation.lastSeq - conversation.unread, this.readSeq.get(conversation.id) ?? 0);
    if (!this.client || seq <= cursor) return;
    this.readSeq.set(conversation.id, seq);
    void this.client
      .call(HomeOps.read, { conversation: conversation.id, seq, idempotencyKey: this.key("read") })
      .catch(() => this.readSeq.delete(conversation.id));
  }

  /** Applies one coalesced host batch. */
  private apply(batch: HomeEventBatch): void {
    const patch: Partial<HomeSnapshot> = {};
    if (batch.connection) patch.connection = batch.connection;
    // Typing is ephemeral: a reconnect or inbox refetch ends every indicator.
    if (batch.connection || batch.inboxStale) patch.typing = [];
    // Each presence frame is the whole set, so only lost frames make it stale: lost connection or stream overflow (an inbox refetch keeps it: conversation sockets stay subscribed).
    // Unknown shows as nobody; the owner's next set restores them.
    if (batch.connection || batch.presenceLost) {
      this.viewingBy.clear();
      patch.viewing = [];
    }
    if (batch.connection === "offline") {
      this.drafts.clear();
      this.live.clear();
    }
    // Drafts first, then typing off and posted messages: a reply posting in the same batch as its last draft item ends the draft, and a late item cannot revive it.
    for (const item of batch.drafts ?? []) this.drafts.apply(item);
    for (const entry of batch.typing ?? []) if (!entry.on) this.drafts.typingOff(entry.conversation, entry.participant);
    for (const message of batch.messages ?? []) this.drafts.posted(message);
    if (batch.runs?.length) this.runs.apply(batch.runs);
    if (batch.scheduled?.length) this.scheduled.changed(batch.scheduled);
    // A reconnect may have missed queue events: reread.
    if (batch.connection === "online") this.scheduled.changed();
    if (batch.avatars?.length) this.avatars?.changed(batch.avatars);
    if (batch.messages?.length) this.runs.noteMessages(batch.messages);
    this.applyLive(batch);
    let conversations: Map<string, HomeConversation> | undefined;
    for (const conversation of batch.conversations ?? []) {
      conversations ??= new Map(this.snapshot.conversations);
      conversations.set(conversation.id, conversation);
    }
    for (const id of batch.removed ?? []) {
      conversations ??= new Map(this.snapshot.conversations);
      conversations.delete(id);
      this.recent.forget(id);
    }
    for (const change of batch.inbox ?? []) {
      const current = (conversations ?? this.snapshot.conversations).get(change.conversation);
      if (!current) continue;
      conversations ??= new Map(this.snapshot.conversations);
      const next: HomeConversation = { ...current, pinned: change.pinned };
      delete next.pinPosition;
      delete next.markedUnread;
      if (change.pinPosition !== undefined) next.pinPosition = change.pinPosition;
      if (change.markedUnread) next.markedUnread = true;
      conversations.set(change.conversation, next);
    }
    if (conversations) patch.conversations = conversations;
    const selected = this.snapshot.selected;
    const incoming = (batch.messages ?? []).filter((message) => message.conversation === selected);
    if (incoming.length > 0)
      patch.messages = this.withRetracting(mergeMessages(this.snapshot.messages, incoming, WINDOW));
    const left = this.settled(batch.messages ?? []);
    if (left) patch.pending = left;
    const activity = this.activityAfter(batch);
    if (activity) patch.activity = activity;
    // The open thread's view also takes its root and replies from events (reply, edit).
    const view = this.snapshot.threadView;
    const threadIncoming: HomeMessage[] = [];
    if (view && incoming.length > 0) {
      // Merged copies: a reply without a root gets its thread's root (model `withThreadRoots`).
      let merged: Map<string, HomeMessage> | null = null;
      if (patch.messages && patch.messages.length > 0) {
        merged = new Map<string, HomeMessage>();
        for (let i = 0; i < patch.messages.length; i += 1) {
          const msg = patch.messages[i]!;
          merged.set(msg.id, msg);
        }
      }
      for (let i = 0; i < incoming.length; i += 1) {
        const raw = incoming[i]!;
        const msg = merged?.get(raw.id) ?? raw;
        if (msg.id === view.root || threadOf(msg) === view.root) threadIncoming.push(msg);
      }
    }
    if (view && threadIncoming.length > 0) {
      // Only what follows the loaded pages: a reply between pages comes with the next page.
      let tail = threadIncoming;
      if (view.hasMore) {
        const loadedSeqs = new Set<number>();
        for (let i = 0; i < view.messages.length; i += 1) loadedSeqs.add(view.messages[i]!.seq);
        tail = [];
        for (let i = 0; i < threadIncoming.length; i += 1) {
          const msg = threadIncoming[i]!;
          if (loadedSeqs.has(msg.seq)) tail.push(msg);
        }
      }
      patch.threadView = {
        ...view,
        messages: this.withRetracting(mergeMessages(view.messages, tail, Number.MAX_SAFE_INTEGER)),
      };
    }
    if (batch.presence)
      for (const entry of batch.presence) {
        const people = new Set<string>();
        for (let i = 0; i < entry.participants.length; i += 1) {
          const p = entry.participants[i]!;
          if (p.viewing) people.add(p.participant);
        }
        if (people.size) this.viewingBy.set(entry.conversation, people);
        else this.viewingBy.delete(entry.conversation);
        if (entry.conversation === selected) {
          const viewing: string[] = [];
          for (const id of people) viewing.push(id);
          patch.viewing = viewing;
        }
      }
    if (batch.typing && selected) {
      const typing = new Set(this.snapshot.typing);
      for (const entry of batch.typing) {
        if (entry.conversation !== selected) continue;
        if (entry.on) typing.add(entry.participant);
        else typing.delete(entry.participant);
      }
      patch.typing = [...typing];
    }
    if (selected) {
      const draft = this.drafts.draft(selected);
      if (draft?.text !== this.snapshot.draft?.text || draft?.turn !== this.snapshot.draft?.turn) patch.draft = draft;
    }
    this.set(patch);
    // The open row left the list (removed, archived): no longer viewed.
    if (conversations) this.syncViewing();
    const open = selected ? this.snapshot.conversations.get(selected) : undefined;
    if (open && incoming.length > 0 && !isPageHidden()) {
      if (this.readsItself()) {
        let maxSeq = incoming[0]!.seq;
        for (let i = 1; i < incoming.length; i += 1) {
          const seq = incoming[i]!.seq;
          if (seq > maxSeq) maxSeq = seq;
        }
        this.markRead(open, maxSeq);
      }
    }
    if (batch.inboxStale) void this.reloadInbox();
    else if (selected && batch.stale?.includes(selected)) void this.reloadPage(selected);
  }

  /** A batch's live frames, then what ends live text: a run leaving `running`, or a posted reply (replaces streaming text). A missed frame requests the conversation's snapshot. */
  private applyLive(batch: HomeEventBatch): void {
    if (batch.live?.length) {
      for (const conversation of this.live.apply(batch.live.map((frame) => this.withAuthor(frame))))
        void this.loadLive(conversation);
    }
    for (const { run, steps } of batch.runs ?? []) {
      if (run.status !== "running") this.live.end(run.conversation, run.author, run.id);
      const rows: string[] = [];
      for (let i = 0; i < steps.length; i += 1) {
        const step = steps[i]!;
        if (step.kind === "talk" || step.kind === "thought") rows.push(step.id);
      }
      if (rows.length) this.live.rowsWritten(run.conversation, run.author, run.id, rows);
    }
    for (const message of batch.messages ?? []) this.live.posted(message, (m) => this.runs.forReply(m)?.run.id);
  }

  /** A frame from an owner that stamps no author: uses its run's (the running run with that id). */
  private withAuthor(frame: HomeLiveFrame): HomeLiveFrame {
    if (frame.type === "run.live") {
      const runs = frame.runs.map((run) =>
        run.author ? run : { ...run, author: this.runAuthor(frame.conversation, run.run) },
      );
      return { ...frame, runs };
    }
    return frame.author ? frame : { ...frame, author: this.runAuthor(frame.conversation, frame.run) };
  }

  /** Author of the one running run with that id (owner stamps no author). Two Chiefs with the same run id yield nothing, avoiding misattribution. */
  private runAuthor(conversation: string, run: string): string | undefined {
    return this.runs.soleRunningAuthor(conversation, run);
  }

  /** The owner's `run.live` snapshot of a conversation (open, reconnect, gap). A Cloud owner answers with a live event; a host without live frames answers nothing. */
  private async loadLive(conversation: string): Promise<void> {
    if (!this.client) return;
    try {
      const snapshot = await this.client.call<HomeLiveSnapshot | null>(HomeOps.live, { conversation });
      if (snapshot && snapshot.type === "run.live") this.live.snapshot(this.withAuthor(snapshot) as HomeLiveSnapshot);
    } catch {
      // No live text: the run card and the typing row show what the runs and typing say.
    }
  }

  /** Who types or writes a reply per conversation after this batch (undefined: no change). Rebuilt from the typing map and live drafts each time, so a draft ending without a posted message, or ended by page reload, clears too. */
  private activityAfter(batch: HomeEventBatch): ReadonlyMap<string, ReadonlySet<string>> | undefined {
    // A reconnect or inbox refetch ends every indicator.
    if (batch.connection || batch.inboxStale) this.typingBy.clear();
    for (const entry of batch.typing ?? []) {
      const people = this.typingBy.get(entry.conversation) ?? new Set<string>();
      if (entry.on) people.add(entry.participant);
      else people.delete(entry.participant);
      if (people.size > 0) this.typingBy.set(entry.conversation, people);
      else this.typingBy.delete(entry.conversation);
    }
    // A posted message ends its author's typing.
    for (const message of batch.messages ?? []) this.typingBy.get(message.conversation)?.delete(message.author);
    const touched =
      batch.connection ||
      batch.inboxStale ||
      batch.typing?.length ||
      batch.drafts?.length ||
      batch.messages?.length ||
      batch.runs?.length;
    return touched ? this.currentActivity() : undefined;
  }

  /** Typing plus the running drafts, by conversation. */
  private currentActivity(): ReadonlyMap<string, ReadonlySet<string>> {
    const next = new Map<string, ReadonlySet<string>>();
    const collect = (conversation: string) => {
      const typing = this.typingBy.get(conversation);
      const draft = this.drafts.draft(conversation);
      const running = this.runs.running(conversation);
      if ((!typing || typing.size === 0) && !draft && running.length === 0) return;
      const people = new Set<string>(typing);
      if (draft) people.add(draft.participant);
      // A Chief with a running run is working, also between tool calls.
      for (let i = 0; i < running.length; i += 1) people.add(running[i]!.author);
      if (people.size > 0) next.set(conversation, people);
    };
    this.typingBy.forEach((_set, conversation) => collect(conversation));
    this.snapshot.conversations.forEach((_conv, conversation) => {
      if (!this.typingBy.has(conversation)) collect(conversation);
    });
    return next;
  }

  /** Reads the runs of these messages' replies (agent messages carry their run's key), then pages run history far enough to include silent runs attached to messages in this window. A host without runs answers nothing: no run cards. */
  private async loadRuns(conversation: string, messages: readonly HomeMessage[], newest: boolean): Promise<void> {
    if (!this.client) return;
    // A newest reload with no messages still needs background-run discovery; an empty older page has no anchors and must not start a history scan.
    if (messages.length === 0 && !newest) return;
    const generation = this.generation;
    const life = this.life;
    const agents = new Set<string>();
    const participants = this.snapshot.conversations.get(conversation)?.participants;
    if (participants) {
      for (let i = 0; i < participants.length; i += 1) {
        const participant = participants[i]!;
        if (participant.kind === "agent") agents.add(participant.id);
      }
    }
    const active = () => generation === this.generation && life === this.life;
    const replyKeys = new Set<string>();
    const unresolvedReplies = new Set<string>();
    const seenTurns = new Set<string>();
    const turns: string[] = [];
    const messageIds = new Set<string>();
    for (let i = 0; i < messages.length; i += 1) {
      const message = messages[i]!;
      messageIds.add(message.id);
      if (message.clientMessageId && agents.has(message.author)) {
        const key = `${message.author}\0${message.clientMessageId}`;
        replyKeys.add(key);
        unresolvedReplies.add(key);
        if (!seenTurns.has(message.clientMessageId)) {
          seenTurns.add(message.clientMessageId);
          turns.push(message.clientMessageId);
        }
      }
    }
    const published = new Map<string, HomeRun>();
    // With no messages there are no answer keys to resolve, but the newest-runs query still restores background activity on reopen.
    let answersComplete = true;
    // Publish and hydrate each successful batch before requesting more history, so a slow or failed later page cannot hold back rows already found.
    const publish = async (runs: readonly HomeRun[], direct = false) => {
      if (!active()) return;
      const fresh: HomeRun[] = [];
      for (const run of runs) {
        const reply = run.turn ? `${run.author}\0${run.turn}` : undefined;
        if (reply) unresolvedReplies.delete(reply);
        const key = `${run.author}\0${run.id}`;
        const previous = published.get(key);
        // Direct queries and history often return the same summary. Invalidate unversioned cached steps once per load, or a later duplicate undoes hydration.
        if (
          previous &&
          previous.rev >= run.rev &&
          previous.updatedAt >= run.updatedAt &&
          previous.stepCount >= run.stepCount &&
          previous.status === run.status
        )
          continue;
        published.set(key, run);
        fresh.push(run);
      }
      this.runs.setRuns(fresh);
      for (const run of fresh) {
        if (!active()) return;
        const reply = run.turn ? `${run.author}\0${run.turn}` : undefined;
        if (direct || run.answers.some((answer) => messageIds.has(answer)) || (reply && replyKeys.has(reply))) {
          // Cloud has no increasing revision to unlock a failed read, so each fresh lookup is a retry boundary; mounted cards alone must not retry failures in a loop.
          if (run.rev === 0) this.failedRuns.delete(`${run.conversation}\0${run.author}\0${run.id}`);
          if (readDetail(conversation) === "messages") await this.loadRunSteps(run);
        }
      }
    };
    try {
      for (const [field, ids] of [
        ["turns", turns],
        ["answers", [...messageIds]],
      ] as const) {
        for (let offset = 0; offset < ids.length; offset += 200) {
          if (!active()) return;
          const list: HomeRunList = await this.client
            .call<HomeRunList>(HomeOps.runs, {
              conversation,
              [field]: ids.slice(offset, offset + 200),
            })
            .catch(() => ({ runs: [], hasMore: false }));
          if (!active()) return;
          if (field === "answers" && list.answersComplete !== true) answersComplete = false;
          await publish(list.runs, true);
        }
      }
      // Local answer lookups cover silent reports regardless of assignment start time. Cloud lacks them: scan past the timestamp boundary until loaded reply keys resolve, publishing each page at once.
      const oldestMessageAt = messages.reduce<number | undefined>(
        (oldest, message) => (oldest === undefined ? message.createdAt : Math.min(oldest, message.createdAt)),
        undefined,
      );
      let beforeStartedAt: number | undefined;
      let page = 0;
      for (;;) {
        if (!active()) return;
        const params: Record<string, unknown> = { conversation, limit: newest && page === 0 ? 20 : 50 };
        page += 1;
        if (beforeStartedAt !== undefined) params.beforeStartedAt = beforeStartedAt;
        let list: HomeRunList;
        try {
          list = await this.client.call<HomeRunList>(HomeOps.runs, params);
        } catch {
          break;
        }
        if (!active()) return;
        await publish(list.runs);
        const oldestRun = list.runs.reduce<number | undefined>(
          (oldest, run) => (oldest === undefined ? run.startedAt : Math.min(oldest, run.startedAt)),
          undefined,
        );
        if (
          !list.hasMore ||
          oldestRun === undefined ||
          (unresolvedReplies.size === 0 &&
            (answersComplete || (oldestMessageAt !== undefined && oldestRun <= oldestMessageAt)))
        )
          break;
        // The protocol uses a strict less-than cursor; guard malformed owners that do not move it.
        if (beforeStartedAt !== undefined && oldestRun >= beforeStartedAt) break;
        beforeStartedAt = oldestRun;
      }
    } catch {
      // Runs are display only; a host or owner without them shows plain messages.
    }
  }

  /** Reads every step of a run from its owner (pages of steps by revision). */
  loadRunSteps = async (run: HomeRun): Promise<void> => {
    const key = `${run.conversation}\0${run.author}\0${run.id}`;
    const readKey = `${this.generation}\0${this.life}\0${key}`;
    if (!this.client || this.loadingRuns.has(readKey)) return;
    const failed = this.failedRuns.get(key);
    if (failed !== undefined && failed >= run.rev) return;
    const held = this.runs.get(run.conversation, run.author, run.id);
    if (held?.complete && held.run.rev >= run.rev && held.run.stepCount >= run.stepCount) return;
    const generation = this.generation;
    const life = this.life;
    const previous = this.runReadTail;
    let release!: () => void;
    this.runReadTail = new Promise<void>((resolve) => {
      release = resolve;
    });
    this.loadingRuns.add(readKey);
    try {
      await previous;
      if (generation !== this.generation || life !== this.life) return;
      // The local owner pages by revision; a Cloud brain (keyed by its Chief) by seq.
      let afterRev = 0;
      let afterSeq = 0;
      const steps: HomeRunStep[] = [];
      let latest = run;
      let complete = false;
      for (;;) {
        const read = await this.client.call<HomeRunPage>(HomeOps.run, {
          conversation: run.conversation,
          run: run.id,
          agent: run.author,
          afterRev,
          afterSeq,
        });
        if (generation !== this.generation || life !== this.life) return;
        latest = read.run;
        steps.push(...read.steps);
        let nextRev = afterRev;
        let nextSeq = afterSeq;
        for (let i = 0; i < read.steps.length; i += 1) {
          const step = read.steps[i]!;
          if (step.rev > nextRev) nextRev = step.rev;
          if (step.seq > nextSeq) nextSeq = step.seq;
        }
        const advanced = nextRev > afterRev || nextSeq > afterSeq;
        afterRev = nextRev;
        afterSeq = nextSeq;
        if (!read.hasMore) {
          complete = true;
          break;
        }
        // An owner claiming another page but returning no new cursor must not spin forever. Keep the partial read retryable so a later event can advance it.
        if (read.steps.length === 0 || !advanced) break;
      }
      if (complete) this.failedRuns.delete(key);
      else this.failedRuns.set(key, latest.rev);
      this.runs.setSteps(latest, steps, complete);
    } catch {
      // Display only: the card keeps the summary and the steps events brought.
      if (generation === this.generation && life === this.life) this.failedRuns.set(key, run.rev);
    } finally {
      this.loadingRuns.delete(readKey);
      release();
    }
  };

  private key(kind: string): string {
    return `home-channels-${kind}-${Date.now().toString(36)}-${(this.nextKey++).toString(36)}`;
  }

  private set(patch: Partial<HomeSnapshot>): void {
    const previous = this.snapshot;
    this.snapshot = { ...previous, ...patch };
    if (
      previous.messages !== this.snapshot.messages ||
      previous.threadView?.messages !== this.snapshot.threadView?.messages
    )
      this.runs.setLoadedMessages([...this.snapshot.messages, ...(this.snapshot.threadView?.messages ?? [])]);
    if (patch.pending) this.carry.entries = patch.pending;
    for (const listener of this.listeners) listener();
  }
}

/** The stats map with these owner stats replacing the roots they name. */
function withStats(
  current: ReadonlyMap<string, HomeThreadStats>,
  stats: readonly HomeThreadStats[] | undefined,
): ReadonlyMap<string, HomeThreadStats> {
  if (!stats || stats.length === 0) return current;
  const next = new Map(current);
  for (const entry of stats) next.set(entry.root, entry);
  return next;
}

/** The Chief DM first, else the newest conversation. */
function defaultSelection(conversations: readonly HomeConversation[]): string | undefined {
  let newest: HomeConversation | undefined;
  for (let i = 0; i < conversations.length; i += 1) {
    const c = conversations[i]!;
    if (c.kind === "chief") return c.id;
    if (newest === undefined || c.updatedAt > newest.updatedAt) newest = c;
  }
  return newest?.id;
}

/** The window's messages a page starting at `first` keeps: those from `first` on (events merged during the read), and older ones only while gapless up to the page. A window ending before the page starts (more than a page arrived, a reconnect) would leave a hole no older page fills, so it restarts at the page (#25570). */
/**
 * The newest page of the last few conversations shown (at most `size`, each at most `page`
 * messages, least recently left dropped first): drawn on a revisit while its page is reread.
 * Drawn copies are marked (`seeded`) so the page's answer replaces them instead of joining
 * them as events; an event's newer copy is a new object and joins.
 */
export class RecentPages {
  private readonly pages = new Map<string, readonly HomeMessage[]>();
  /** Copies the shown conversation was seeded with, until its page answered. */
  private marks = new WeakSet<HomeMessage>();

  constructor(
    private readonly size: number,
    private readonly page: number,
  ) {}

  /** `conversation` was left showing `messages` (other conversations' are ignored). */
  keep(conversation: string, messages: readonly HomeMessage[]): void {
    const limit = this.page;
    let own: HomeMessage[];
    if (limit <= 0 || messages.length === 0) {
      own = [];
    } else {
      const start = Math.max(0, messages.length - limit);
      let tailAllMatch = true;
      for (let i = messages.length - 1; i >= start; i -= 1) {
        if (messages[i]!.conversation !== conversation) {
          tailAllMatch = false;
          break;
        }
      }
      if (tailAllMatch) {
        own = messages.slice(start);
      } else {
        own = [];
        for (let i = messages.length - 1; i >= 0 && own.length < limit; i -= 1) {
          const message = messages[i]!;
          if (message.conversation === conversation) own.push(message);
        }
        own.reverse();
      }
    }
    this.pages.delete(conversation);
    if (!own.length) return;
    this.pages.set(conversation, own);
    for (const oldest of this.pages.keys()) {
      if (this.pages.size <= this.size) break;
      this.pages.delete(oldest);
    }
  }

  /** What `conversation` showed when left, marked as a seed (empty: nothing kept). */
  seed(conversation: string): HomeMessage[] {
    const kept = this.pages.get(conversation);
    this.marks = new WeakSet(kept);
    return kept ? [...kept] : [];
  }

  /** `message` is a kept copy drawn on a revisit, not one the owner sent since. */
  seeded(message: HomeMessage): boolean {
    return this.marks.has(message);
  }

  /** The page answered: no copy on screen is a seed any more. */
  release(): void {
    this.marks = new WeakSet();
  }

  /** The conversation is gone: nothing of it is drawn again. */
  forget(conversation: string): void {
    this.pages.delete(conversation);
  }
}

function joining(window: readonly HomeMessage[], first: number | undefined): HomeMessage[] {
  if (first === undefined) return window.slice();
  const len = window.length;
  if (len === 0) return [];
  let strictlyAscending = true;
  for (let i = 1; i < len; i += 1) {
    if (!(window[i]!.seq > window[i - 1]!.seq)) {
      strictlyAscending = false;
      break;
    }
  }
  if (strictlyAscending) {
    let lo = 0;
    let hi = len;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (window[mid]!.seq < first) lo = mid + 1;
      else hi = mid;
    }
    let next = first - 1;
    let start = lo;
    while (start > 0 && window[start - 1]!.seq === next) {
      start -= 1;
      next -= 1;
    }
    return window.slice(start);
  }
  const older: HomeMessage[] = [];
  const rest: HomeMessage[] = [];
  for (let i = 0; i < len; i += 1) {
    const m = window[i]!;
    if (m.seq < first) older.push(m);
    else rest.push(m);
  }
  older.sort((a, b) => b.seq - a.seq);
  const kept: HomeMessage[] = [];
  let next = first - 1;
  for (let i = 0; i < older.length; i += 1) {
    const message = older[i]!;
    if (message.seq !== next) break;
    kept.push(message);
    next -= 1;
  }
  kept.reverse();
  for (let i = 0; i < rest.length; i += 1) kept.push(rest[i]!);
  return kept;
}

/** The owner refused a send for a file it does not hold (home-core `unknown_attachment`). */
function unknownAttachment(error: unknown): boolean {
  if (!isPageError(error)) return false;
  return error.code.includes("unknown_attachment") || error.message.includes("unknown_attachment");
}
