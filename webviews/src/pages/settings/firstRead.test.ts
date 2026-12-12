// The page is shown once `start()` ends (mount.tsx holds its first paint on it), so `start()` must
// end with the user's values in the store. It ended with none when another read began while its
// own was out: the newer read cancels the older (`refresh`), and the older counted as done. The
// host says the link's state right after the subscribe reply (PageRouter.subscribe), which is such
// a read; so on a first open the page could be shown with every control disabled at its default
// for a few refreshes, then enabled (films of 2026-12-08: 2 of 3 first opens of a launch).
import { expect, test } from "bun:test";
import type { ListRow, SettingsClient } from "./ops";
import { schema } from "./schema";
import { SettingsStore } from "./store";
import type { ChangeEvent, SettingsTransport } from "./transport";

type Listener = { changed(event: ChangeEvent): void; connection(connected: boolean): void };

/** An owner whose reads answer only when the test lets them. */
function owner() {
  let listener: Listener | null = null;
  const waiting: Array<() => void> = [];
  const asked: Array<() => void> = [];
  const o = {
    reads: 0,
    held: true,
    /** Resolves once `count` reads were asked for. */
    async asked(count: number) {
      while (o.reads < count) await new Promise<void>((resolve) => asked.push(resolve));
    },
    /** Every read asked so far, and every later one, answers. */
    answer() {
      o.held = false;
      for (const go of waiting.splice(0)) go();
    },
    say(event: (listener: Listener) => void) {
      if (listener) event(listener);
    },
    transport: {
      async get() {
        o.reads += 1;
        for (const heard of asked.splice(0)) heard();
        if (o.held) await new Promise<void>((resolve) => waiting.push(resolve));
        const rows: ListRow[] = schema.rows.map((row) => ({
          key: row.key,
          value: row.default,
          default: row.default,
          customized: false,
          managed: null,
        }));
        return { rows, snapshot: { revision: o.reads, schema_hash: "", effective: {}, managed: {}, diagnostics: [] } };
      },
      async set() {},
      async reset() {},
      async subscribe(next: Listener) {
        listener = next;
        return () => {
          listener = null;
        };
      },
    } satisfies SettingsTransport,
  };
  return o;
}

const noHost: SettingsClient = {
  call: () => Promise.reject({ code: "cmux.protocol.unknown_op", message: "none" }),
  subscribe: () => Promise.reject(new Error("none")),
};

const settle = async () => {
  for (let i = 0; i < 5; i++) await new Promise((resolve) => setTimeout(resolve, 0));
};

const during: Array<[string, (listener: Listener) => void]> = [
  ["the host's word that the link is up", (listener) => listener.connection(true)],
  [
    "a change by another writer",
    (listener) => listener.changed({ keys: [schema.rows[0]!.key], revision: 7 } as ChangeEvent),
  ],
  ["the link dropping and coming back", (listener) => (listener.connection(false), listener.connection(true))],
];

for (const [what, event] of during) {
  test(`start() ends with the values when ${what} lands while its first read is out`, async () => {
    const o = owner();
    const store = new SettingsStore(noHost, { transport: o.transport, disconnectGraceMs: 200 });
    let started = false;
    const start = store.start().then(() => {
      started = true;
    });
    await o.asked(1);
    o.say(event);
    await settle();
    // Nothing answered yet: the page has no values, so it is not ready to be shown.
    expect(store.getSnapshot().readable).toBe(false);
    expect(started).toBe(false);
    o.answer();
    await start;
    expect(store.getSnapshot().readable).toBe(true);
    store.dispose();
  });
}

test("the host's first word that the link is up reads nothing a second time", async () => {
  for (const early of [true, false]) {
    const o = owner();
    const store = new SettingsStore(noHost, { transport: o.transport, disconnectGraceMs: 200 });
    const start = store.start();
    // The word comes after the subscribe reply: before the first read is asked for, or while it is out.
    if (!early) await o.asked(1);
    else await Promise.resolve();
    o.say((listener) => listener.connection(true));
    await settle();
    o.answer();
    await start;
    await settle();
    expect([early, o.reads]).toEqual([early, 1]);
    expect(store.getSnapshot().readable).toBe(true);
    store.dispose();
  }
});
