// Regression tests for non-agent page first-paint readiness and parallel boot RPCs:
// - bootPageDiff releases onFirstScreen immediately after render, before post-render prefs/commands streams.
// - ForumStore.start() deduplicates concurrent boot + subscribe calls into one snapshot RPC.
// - AppsStore, HistoryStore, KeybindingsStore, FeedStore, and ChiefViewsStore issue independent boot RPCs in parallel.
import { expect, test } from "bun:test";
import { bootPageDiff } from "../../diff/pageBoot";
import { PAGE_CONNECTION } from "./pageStreams";
import type { PageClient } from "./pageClient";
import { AppsStore } from "../apps/store";
import { AppsOps } from "../apps/types";
import { ChiefViewsStore } from "../chief-views/store";
import { ChiefViewsOps } from "../chief-views/types";
import { FeedStore } from "../feed/store";
import { FeedOps } from "../feed/types";
import { ForumOps, ForumStore } from "../forum/store";
import { HistoryStore } from "../history/store";
import { HistoryOps } from "../history/types";
import { KeybindingsStore } from "../keybindings/store";
import { KeybindingOps } from "../keybindings/types";

test("bootPageDiff invokes onFirstScreen immediately after render, before prefs/commands streams finish", async () => {
  const events: string[] = [];
  let releasePrefs!: () => void;
  const page: PageClient = {
    async call<R>(op: string): Promise<R> {
      if (op === "cmux.diff.config") {
        return {
          mode: "git",
          payload: { title: "Diff", files: [] },
          ops: [],
        } as R;
      }
      return {} as R;
    },
    subscribe(stream: string) {
      if (stream === "cmux.diff.prefs") {
        return new Promise<() => void>((resolve) => {
          releasePrefs = () => resolve(() => undefined);
        });
      }
      return Promise.resolve(() => undefined);
    },
    handle() {
      return () => undefined;
    },
  };

  const boot = bootPageDiff(
    page,
    () => {
      events.push("render");
    },
    () => undefined,
    undefined,
    undefined,
    undefined,
    () => {
      events.push("firstScreen");
    },
  );
  // Wait for render + onFirstScreen to run while prefs stream is still pending.
  for (let i = 0; i < 12; i++) await Promise.resolve();
  expect(events).toEqual(["render", "firstScreen"]);
  releasePrefs();
  await boot;
});

test("ForumStore.start() deduplicates boot start and initial subscribe into a single snapshot RPC", async () => {
  let snapshotCalls = 0;
  let resolveSnapshot!: (value: unknown) => void;
  const client: PageClient = {
    call<R>(op: string): Promise<R> {
      if (op === ForumOps.snapshot) {
        snapshotCalls += 1;
        return new Promise<R>((resolve) => {
          resolveSnapshot = (value) => resolve(value as R);
        });
      }
      return Promise.resolve({} as R);
    },
    subscribe: async () => () => undefined,
    handle: () => () => undefined,
  };

  const store = new ForumStore(client);
  const first = store.start();
  const stop = store.subscribe(() => undefined);
  expect(snapshotCalls).toBe(1);
  resolveSnapshot({ status: "ready", team: "cmux", feed: "live", spaces: [], threads: [], comments: {} });
  await first;
  stop();
});

test("AppsStore.start() subscribes to watch and page streams concurrently", async () => {
  const inFlight: string[] = [];
  const resolvers: Array<() => void> = [];
  const client: PageClient = {
    call: async () => ({ apps: [], installed: [], updates: [] }) as never,
    subscribe(stream: string) {
      inFlight.push(stream);
      return new Promise<() => void>((resolve) => {
        resolvers.push(() => resolve(() => undefined));
      });
    },
    handle: () => () => undefined,
  };

  const store = new AppsStore(client);
  const started = store.start();
  expect(inFlight).toContain(AppsOps.watch);
  expect(inFlight).toContain(PAGE_CONNECTION);
  for (const resolve of resolvers) resolve();
  await started;
  store.stop();
});

test("HistoryStore.start() starts initial entry reload without waiting for followChanges", async () => {
  const ops: string[] = [];
  let releaseChanges!: () => void;
  const client: PageClient = {
    call<R>(op: string): Promise<R> {
      ops.push(`call:${op}`);
      if (op === HistoryOps.list) return Promise.resolve({ entries: [], hasMore: false } as R);
      return Promise.resolve({} as R);
    },
    subscribe(stream: string) {
      ops.push(`sub:${stream}`);
      if (stream === HistoryOps.changed) {
        return new Promise<() => void>((resolve) => {
          releaseChanges = () => resolve(() => undefined);
        });
      }
      return Promise.resolve(() => undefined);
    },
    handle: () => () => undefined,
  };

  const store = new HistoryStore(client);
  const started = store.start();
  for (let i = 0; i < 12; i++) await Promise.resolve();
  // Entries read must already be dispatched while HistoryOps.changed subscription is still pending.
  expect(ops).toContain(`sub:${HistoryOps.changed}`);
  expect(ops).toContain(`call:${HistoryOps.list}`);
  releaseChanges();
  await started;
  store.stop();
});

test("KeybindingsStore.start() subscribes to changed, recorded, and page streams in parallel", async () => {
  const inFlight: string[] = [];
  const resolvers: Array<() => void> = [];
  const client: PageClient = {
    call: async () => ({ bindings: [], layers: [] }) as never,
    subscribe(stream: string) {
      inFlight.push(stream);
      return new Promise<() => void>((resolve) => {
        resolvers.push(() => resolve(() => undefined));
      });
    },
    handle: () => () => undefined,
  };

  const store = new KeybindingsStore(client);
  const started = store.start();
  expect(inFlight).toContain(KeybindingOps.changed);
  expect(inFlight).toContain(KeybindingOps.recorded);
  expect(inFlight).toContain(PAGE_CONNECTION);
  for (const resolve of resolvers) resolve();
  await started;
  store.stop();
});

test("FeedStore.start() subscribes to view, reports, and page streams in parallel", async () => {
  const inFlight: string[] = [];
  const resolvers: Array<() => void> = [];
  const client: PageClient = {
    call: async () => ({ items: [], reports: [], connections: [] }) as never,
    subscribe(stream: string) {
      inFlight.push(stream);
      return new Promise<() => void>((resolve) => {
        resolvers.push(() => resolve(() => undefined));
      });
    },
    handle: () => () => undefined,
  };

  const store = new FeedStore(client, "#/inbox");
  const started = store.start();
  expect(inFlight).toContain(FeedOps.viewChanged);
  expect(inFlight).toContain(FeedOps.reportsChanged);
  expect(inFlight).toContain(PAGE_CONNECTION);
  for (const resolve of resolvers) resolve();
  await started;
  store.stop();
});

test("ChiefViewsStore.start() subscribes to agentsChanged and reads agents in parallel", async () => {
  const started: string[] = [];
  const resolvers: Array<() => void> = [];
  const client: PageClient = {
    call<R>(op: string): Promise<R> {
      started.push(`call:${op}`);
      return new Promise<R>((resolve) => {
        resolvers.push(() => resolve({ agents: [] } as R));
      });
    },
    subscribe(stream: string) {
      started.push(`sub:${stream}`);
      return new Promise<() => void>((resolve) => {
        resolvers.push(() => resolve(() => undefined));
      });
    },
    handle: () => () => undefined,
  };

  const store = new ChiefViewsStore(client, []);
  const boot = store.start();
  expect(started).toContain(`sub:${ChiefViewsOps.agentsChanged}`);
  expect(started).toContain(`call:${ChiefViewsOps.agents}`);
  for (const resolve of resolvers) resolve();
  await boot;
  store.stop();
});
