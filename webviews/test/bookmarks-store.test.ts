// The Bookmarks page's store over the mock provider: it reads the host state then the tree, re-lists
// on a newer revision of its profile only, drops stale search replies, makes one apply per action,
// keeps the editor open on a bad URL or a refusal, and reveals a node in its folder.
import { expect, test } from "bun:test";
import { MockBookmarksProvider, longBookmarks, sampleBookmarks } from "../src/pages/bookmarks/mockProvider";
import { BookmarksStore, MAX_APPLY_OPS } from "../src/pages/bookmarks/store";
import { BookmarkOps, HostOps, type Bookmark } from "../src/pages/bookmarks/types";
import { pageError, type PageClient } from "../src/pages/shared/pageClient";

const tick = () => new Promise<void>((done) => setTimeout(done, 0));

async function started(provider = new MockBookmarksProvider()) {
  let keys = 0;
  const store = new BookmarksStore(provider, { newKey: () => `k${++keys}`, newFolderTitle: "New Folder" });
  await store.start();
  return { store, provider };
}

const byTitle = (store: BookmarksStore, title: string): Bookmark =>
  [...store.getSnapshot().tree.nodes.values()].find((node) => node.title === title)!;
const titlesOf = (rows: readonly Bookmark[]) => rows.map((row) => row.title || row.url);
const applies = (provider: MockBookmarksProvider) => provider.calls.filter((call) => call.op === BookmarkOps.apply);

test("start reads the host state, then lists the profile's tree", async () => {
  const { store, provider } = await started();
  expect(provider.calls.slice(0, 2).map((call) => call.op)).toEqual([HostOps.state, BookmarkOps.list]);
  expect(provider.calls[1]?.params).toEqual({ browser_profile_id: "default" });
  const snap = store.getSnapshot();
  expect(snap.connection).toBe("connected");
  expect(snap.titles).toEqual({ bar: "Bookmarks Bar", other: "Other Bookmarks" });
  expect(titlesOf(snap.rows)).toEqual(["Work", "GitHub", "Reading", "https://news.ycombinator.com/"]);
});

test("a change of another profile or an old revision is not re-listed; a newer one is", async () => {
  const listeners: Array<(data: unknown) => void> = [];
  let lists = 0;
  const client: PageClient = {
    call: async <R>(op: string) => {
      if (op === HostOps.state) {
        return { browser_profile_id: "p1", bar_title: "Bar", other_title: "Other", can_set_folder_icons: false } as R;
      }
      lists += 1;
      return { bookmarks_revision: 5, bookmarks: [] } as R;
    },
    subscribe: async <E>(stream: string, onEvent: (data: E, seq: number) => void) => {
      if (stream === BookmarkOps.changed) listeners.push(onEvent as (data: unknown) => void);
      return () => undefined;
    },
    handle: () => () => undefined,
  };
  const store = new BookmarksStore(client);
  await store.start();
  expect(lists).toBe(1);
  for (const listener of listeners) {
    listener({ browser_profile_id: "p2", bookmarks_revision: 9 });
    listener({ browser_profile_id: "p1", bookmarks_revision: 5 });
  }
  await tick();
  expect(lists).toBe(1);
  for (const listener of listeners) listener({ browser_profile_id: "p1", bookmarks_revision: 6 });
  await tick();
  expect(lists).toBe(2);
});

test("every keystroke searches and a stale reply is dropped", async () => {
  const replies: Array<(rows: Bookmark[]) => void> = [];
  const provider = new MockBookmarksProvider();
  const call = provider.call.bind(provider);
  provider.call = async <R>(op: string, params: unknown): Promise<R> => {
    if (op !== BookmarkOps.search) return call<R>(op, params);
    return new Promise<R>((done) => replies.push((bookmarks) => done({ bookmarks } as R)));
  };
  const { store } = await started(provider);
  store.setText("r");
  store.setText("ru");
  expect(replies.length).toBe(2);
  const rust = byTitle(store, "Rust docs");
  replies[1]?.([rust]);
  await tick();
  replies[0]?.([byTitle(store, "Reading")]);
  await tick();
  expect(titlesOf(store.getSnapshot().rows)).toEqual(["Rust docs"]);
  store.setText("");
  expect(store.getSnapshot().results).toBeNull();
});

test("a rename plus a move is one apply of an update and a move, then a re-list", async () => {
  const { store, provider } = await started();
  const docs = byTitle(store, "Docs");
  store.startEdit(docs);
  store.setEditor({ title: "Reference", folder: "other" });
  expect(await store.commitEditor()).toBe(true);
  expect(applies(provider).map((call) => call.params)).toEqual([
    {
      ops: [
        { op: "update", bookmark: docs.id, title: "Reference" },
        { op: "move", bookmark: docs.id, parent: "other", index: 2 },
      ],
      idempotency_key: "k1",
    },
  ]);
  expect(provider.calls.at(-1)?.op).toBe(BookmarkOps.list);
  expect(store.getSnapshot().editor).toBeUndefined();
  expect(byTitle(store, "Reference").parent).toBe("other");
});

test("a bad URL keeps the editor open without an apply; a refusal shows inline", async () => {
  const { store, provider } = await started();
  store.startAddBookmark();
  store.setEditor({ title: "x", url: "not a url" });
  expect(await store.commitEditor()).toBe(false);
  expect(store.getSnapshot().editor?.error).toEqual({ kind: "invalidURL" });
  expect(applies(provider)).toEqual([]);

  const refusing = new MockBookmarksProvider(sampleBookmarks(), { refuse: { code: "limit", message: "Too many." } });
  const second = await started(refusing);
  second.store.startAddBookmark();
  second.store.setEditor({ title: "x", url: "example.com" });
  expect(await second.store.commitEditor()).toBe(false);
  // The refusal shows inline as the plain sentence; the daemon's own text stays in the log.
  expect(second.store.getSnapshot().editor?.error).toEqual({
    kind: "refused",
    message: "Something went wrong. Try again.",
  });
  expect(JSON.stringify(second.store.getSnapshot())).not.toContain("Too many.");
});

test("a Save whose reply was lost is retried with the same key; a second Save in flight sends nothing", async () => {
  let lose = true;
  let hold = false;
  let release: () => void = () => {};
  class Flaky extends MockBookmarksProvider {
    override async call<R>(op: string, params: unknown): Promise<R> {
      if (op === BookmarkOps.apply && lose) {
        lose = false;
        await super.call(op, params);
        throw new Error("the reply was lost");
      }
      if (op === BookmarkOps.apply && hold) await new Promise<void>((done) => (release = done));
      return super.call<R>(op, params);
    }
  }
  const provider = new Flaky();
  let keys = 0;
  const store = new BookmarksStore(provider, { newKey: () => `k${++keys}` });
  await store.start();
  store.startAddBookmark();
  store.setEditor({ title: "x", url: "example.com" });
  expect(await store.commitEditor()).toBe(false);
  hold = true;
  const first = store.commitEditor();
  expect(await store.commitEditor()).toBe(false);
  release();
  expect(await first).toBe(true);
  expect(applies(provider).map((call) => (call.params as { idempotency_key: string }).idempotency_key)).toEqual([
    "k1",
    "k1",
  ]);
});

test("a Save that timed out (a retryable error) keeps its key; a final refusal does not", async () => {
  let fail: "timeout" | "refuse" | null = "timeout";
  class Timing extends MockBookmarksProvider {
    override async call<R>(op: string, params: unknown): Promise<R> {
      if (op === BookmarkOps.apply && fail) {
        const kind = fail;
        fail = null;
        if (kind === "timeout") {
          await super.call(op, params);
          throw pageError("cmux.protocol.timeout", "timed out", true);
        }
        throw pageError("operation.failed", "no", false);
      }
      return super.call<R>(op, params);
    }
  }
  const provider = new Timing();
  let keys = 0;
  const store = new BookmarksStore(provider, { newKey: () => `k${++keys}` });
  await store.start();
  store.startAddBookmark();
  store.setEditor({ title: "x", url: "example.com" });
  expect(await store.commitEditor()).toBe(false);
  expect(await store.commitEditor()).toBe(true);
  store.startAddBookmark();
  store.setEditor({ title: "y", url: "example.org" });
  fail = "refuse";
  expect(await store.commitEditor()).toBe(false);
  expect(await store.commitEditor()).toBe(true);
  const sent = applies(provider).map((call) => (call.params as { idempotency_key: string }).idempotency_key);
  expect(sent).toEqual(["k1", "k1", "k3"]);
});

test("Set and Remove Folder Icon name the page's profile, not the focused tab's", async () => {
  const { store, provider } = await started();
  const work = byTitle(store, "Work");
  await store.setIcon(work);
  await store.clearIcon(work);
  const runs = provider.calls.filter((call) => (call.params as { action?: string })?.action?.includes("Icon"));
  expect(runs.map((call) => (call.params as { args?: unknown }).args)).toEqual([
    { profile: "default" },
    { profile: "default" },
  ]);
});

test("a profile change drops the old profile's search results until the new profile's search answers", async () => {
  let profile = "default";
  let release: () => void = () => {};
  let hold = false;
  class Switching extends MockBookmarksProvider {
    override async call<R>(op: string, params: unknown): Promise<R> {
      if (op === HostOps.state) {
        const state = await super.call<Record<string, unknown>>(op, params);
        return { ...state, browser_profile_id: profile } as R;
      }
      if (op === BookmarkOps.search && hold) await new Promise<void>((done) => (release = done));
      return super.call<R>(op, params);
    }
  }
  const { store, provider } = await started(new Switching());
  store.setText("git");
  await tick();
  expect(store.getSnapshot().results?.length).toBeGreaterThan(0);
  hold = true;
  profile = "work";
  provider.emitHostChanged("state");
  for (let i = 0; i < 5; i++) await tick();
  // The new profile's search is in flight: the old profile's rows are not shown under it.
  expect(store.getSnapshot().profile).toBe("work");
  expect(store.getSnapshot().results).toBeNull();
  release();
  await tick();
  const searches = provider.calls.filter((call) => call.op === BookmarkOps.search);
  expect(searches.at(-1)?.params).toEqual({ browser_profile_id: "work", text: "git" });
});

test("after a profile change, the old profile's rows are gone and no change is sent until the new listing lands", async () => {
  let profile = "default";
  let failList = false;
  class Switching extends MockBookmarksProvider {
    override async call<R>(op: string, params: unknown): Promise<R> {
      if (op === HostOps.state) {
        const state = await super.call<Record<string, unknown>>(op, params);
        return { ...state, browser_profile_id: profile } as R;
      }
      if (op === BookmarkOps.list && failList) {
        this.calls.push({ op, params: params as Record<string, unknown> });
        throw pageError("operation.failed", "the listing stalled", true);
      }
      return super.call<R>(op, params);
    }
  }
  const { store, provider } = await started(new Switching());
  const docs = byTitle(store, "Docs");
  failList = true;
  profile = "work";
  provider.emitHostChanged("state");
  for (let i = 0; i < 5; i++) await tick();
  expect(store.getSnapshot().profile).toBe("work");
  expect(store.getSnapshot().tree.nodes.size).toBe(0);
  // A row id the page still names (a stale drag, a key) sends nothing for the new profile.
  await store.deleteSelection([docs.id]);
  await store.dropInto([docs.id], "other");
  store.startAddBookmark();
  store.setEditor({ title: "x", url: "example.com" });
  expect(await store.commitEditor()).toBe(false);
  expect(applies(provider)).toEqual([]);
  failList = false;
  await store.relist();
  expect(store.getSnapshot().tree.nodes.size).toBeGreaterThan(0);
});

test("a Save that answers after its editor was cancelled leaves the next editor's draft alone", async () => {
  for (const refuse of [false, true]) {
    let release: () => void = () => {};
    let hold = true;
    class Slow extends MockBookmarksProvider {
      override async call<R>(op: string, params: unknown): Promise<R> {
        if (op === BookmarkOps.apply && hold) {
          hold = false;
          await new Promise<void>((done) => (release = done));
          if (refuse) throw pageError("operation.failed", "no", false);
        }
        return super.call<R>(op, params);
      }
    }
    const { store } = await started(new Slow());
    store.startEdit(byTitle(store, "Docs"));
    store.setEditor({ title: "A" });
    const saving = store.commitEditor();
    await tick();
    store.cancelEditor();
    store.startEdit(byTitle(store, "GitHub"));
    store.setEditor({ title: "B draft" });
    release();
    await saving;
    expect(store.getSnapshot().editor?.title).toBe("B draft");
    expect(store.getSnapshot().editor?.error).toBeUndefined();
  }
});

test("a field changed while its Save is in flight is not taken: what was sent is what was shown", async () => {
  let release: () => void = () => {};
  let hold = true;
  class Slow extends MockBookmarksProvider {
    override async call<R>(op: string, params: unknown): Promise<R> {
      if (op === BookmarkOps.apply && hold) {
        hold = false;
        await new Promise<void>((done) => (release = done));
      }
      return super.call<R>(op, params);
    }
  }
  const { store } = await started(new Slow());
  store.startEdit(byTitle(store, "Docs"));
  store.setEditor({ title: "Sent" });
  const saving = store.commitEditor();
  await tick();
  store.setEditor({ title: "Typed while saving" });
  expect(store.getSnapshot().editor?.title).toBe("Sent");
  release();
  expect(await saving).toBe(true);
  expect(byTitle(store, "Sent")).toBeDefined();
});

test("deleting a folder with its child selected is one apply that deletes the folder once", async () => {
  const { store, provider } = await started();
  const work = byTitle(store, "Work");
  const linear = byTitle(store, "Linear");
  await store.deleteSelection([linear.id, work.id]);
  expect(applies(provider).map((call) => call.params.ops)).toEqual([[{ op: "delete", bookmark: work.id }]]);
  expect(store.getSnapshot().tree.nodes.has(linear.id)).toBe(false);
});

test("a drop on a folder row moves into it; a drop into itself makes no call", async () => {
  const { store, provider } = await started();
  const github = byTitle(store, "GitHub");
  const reading = byTitle(store, "Reading");
  await store.dropOnRow([github.id], reading);
  expect(applies(provider).map((call) => call.params.ops)).toEqual([
    [{ op: "move", bookmark: github.id, parent: reading.id, index: 1 }],
  ]);
  const work = byTitle(store, "Work");
  await store.dropInto([work.id], byTitle(store, "Docs").id);
  expect(applies(provider).length).toBe(1);
});

test("reveal clears the search, shows the node's folder and selects it", async () => {
  const { store } = await started();
  store.setText("rust");
  await tick();
  const rust = byTitle(store, "Rust docs");
  store.reveal(rust.id);
  const snap = store.getSnapshot();
  expect(snap.text).toBe("");
  expect(snap.folder).toBe(rust.parent);
  expect(snap.selection).toEqual([rust.id]);
  expect(snap.rows.some((row) => row.id === rust.id)).toBe(true);
});

test("adds go into the shown folder, or the bar while searching", async () => {
  const { store } = await started();
  const work = byTitle(store, "Work");
  store.showFolder(work.id);
  store.startAddFolder();
  expect(store.getSnapshot().editor).toMatchObject({ folder: work.id, title: "New Folder", isFolder: true });
  store.cancelEditor();
  store.setText("git");
  store.startAddBookmark();
  expect(store.getSnapshot().editor?.folder).toBe("bar");
});

test("a reveal asked before the tree arrives shows the node with the first listing", async () => {
  const provider = new MockBookmarksProvider();
  const rust = provider.listing.find((node) => node.title === "Rust docs")!;
  const revealed: string[] = [];
  const store = new BookmarksStore(provider, { onRevealed: (id) => revealed.push(id) });
  store.reveal(rust.id);
  await store.start();
  expect(store.getSnapshot()).toMatchObject({ folder: rust.parent, selection: [rust.id], focus: rust.id });
  expect(revealed).toEqual([rust.id]);
});

test("an icons change asks again only for the rows that had no icon", async () => {
  const { store, provider } = await started();
  const rows = store.getSnapshot().rows;
  await store.requestIcons(rows);
  await store.requestIcons(rows);
  expect(provider.calls.filter((call) => call.op === HostOps.icons).length).toBe(1);
  provider.emitHostChanged("icons");
  await store.requestIcons(rows);
  expect(provider.calls.filter((call) => call.op === HostOps.icons).length).toBe(2);
  // An icons change never re-reads the tree.
  expect(provider.calls.filter((call) => call.op === BookmarkOps.list).length).toBe(1);
});

test("a selection past one apply's bound is said, not sent", async () => {
  const provider = new MockBookmarksProvider(longBookmarks(MAX_APPLY_OPS + 1));
  const store = new BookmarksStore(provider, { tooManyMessage: "too many" });
  await store.start();
  const ids = provider.listing.filter((node) => node.kind === "url").map((node) => node.id);
  await store.deleteSelection(ids);
  expect(applies(provider)).toHaveLength(0);
  expect(store.getSnapshot().notice?.message).toBe("too many");
  await store.deleteSelection(ids.slice(0, MAX_APPLY_OPS));
  expect(applies(provider)).toHaveLength(1);
});

test("a relay resync re-lists (events may have been lost)", async () => {
  const listeners: Array<(data: unknown) => void> = [];
  let lists = 0;
  const client: PageClient = {
    call: async <R>(op: string) => {
      if (op === HostOps.state) {
        return { browser_profile_id: "p1", bar_title: "Bar", other_title: "Other", can_set_folder_icons: false } as R;
      }
      lists += 1;
      return { bookmarks_revision: 5, bookmarks: [] } as R;
    },
    subscribe: async <E>(stream: string, onEvent: (data: E, seq: number) => void) => {
      if (stream === BookmarkOps.changed) listeners.push(onEvent as (data: unknown) => void);
      return () => undefined;
    },
    handle: () => () => undefined,
  };
  const store = new BookmarksStore(client);
  await store.start();
  expect(lists).toBe(1);
  for (const listener of listeners) listener({ resync: true });
  await tick();
  expect(lists).toBe(2);
});

test("clearing or refining search prunes hidden selection, focus, and anchor so Delete cannot remove a bookmark in another folder", async () => {
  const { store, provider } = await started();
  // Viewing Bookmarks Bar; search matches "Rust docs" which lives in a subfolder ("Work / Docs").
  const rust = byTitle(store, "Rust docs");
  const github = byTitle(store, "GitHub");
  expect(rust.parent).not.toBe("bar");
  expect(github.parent).toBe("bar");

  store.setText("rust");
  await tick();
  store.select(rust.id);
  expect(store.getSnapshot().selection).toEqual([rust.id]);
  expect(store.getSnapshot().focus).toBe(rust.id);
  expect(store.getSnapshot().anchor).toBe(rust.id);

  // Clearing search returns to "bar": Rust docs is no longer visible, so selection/focus/anchor must clear.
  store.setText("");
  expect(store.getSnapshot().selection).toEqual([]);
  expect(store.getSnapshot().focus).toBeUndefined();
  expect(store.getSnapshot().anchor).toBeUndefined();
  await store.deleteSelection();
  expect(applies(provider)).toHaveLength(0);

  // Clearing search keeps selection when the selected bookmark IS in the shown folder.
  store.setText("git");
  await tick();
  store.select(github.id);
  store.setText("");
  expect(store.getSnapshot().selection).toEqual([github.id]);
  expect(store.getSnapshot().focus).toBe(github.id);
  expect(store.getSnapshot().anchor).toBe(github.id);

  // Refining a search so the focused/anchored row drops out clears focus and anchor too,
  // allowing Shift-click range selection on the remaining rows to anchor cleanly.
  store.setText("docs");
  await tick();
  expect(store.getSnapshot().selection).toEqual([]);
  expect(store.getSnapshot().focus).toBeUndefined();
  expect(store.getSnapshot().anchor).toBeUndefined();
  const visible = store.getSnapshot().rows;
  expect(visible.length).toBeGreaterThan(0);
  store.select(visible[0]!.id, "range");
  expect(store.getSnapshot().selection).toEqual([visible[0]!.id]);
  expect(store.getSnapshot().anchor).toBe(visible[0]!.id);

  // resetQuery also prunes hidden cross-folder selections.
  store.setText("rust");
  await tick();
  store.select(rust.id);
  store.resetQuery();
  expect(store.getSnapshot().selection).toEqual([]);
  expect(store.getSnapshot().focus).toBeUndefined();
  expect(store.getSnapshot().anchor).toBeUndefined();
});

test("a tree update that moves a selected bookmark out of the shown folder prunes selection, focus, and anchor", async () => {
  const { store, provider } = await started();
  const github = byTitle(store, "GitHub");
  const work = byTitle(store, "Work");
  store.select(github.id);
  expect(store.getSnapshot().selection).toEqual([github.id]);

  // Simulate another window moving GitHub from "bar" into "Work".
  await provider.call(BookmarkOps.apply, {
    ops: [{ op: "move", bookmark: github.id, parent: work.id, index: 0 }],
    idempotency_key: "external-move-1",
  });
  await store.relist();

  expect(store.getSnapshot().folder).toBe("bar");
  expect(store.getSnapshot().selection).toEqual([]);
  expect(store.getSnapshot().focus).toBeUndefined();
  expect(store.getSnapshot().anchor).toBeUndefined();
});
