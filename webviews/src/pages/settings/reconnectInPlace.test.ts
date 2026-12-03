// A daemon blip (cmux.page.connection false then true, PageConnectionWatch.swift) must not
// "refresh" the settings page: rows stay mounted, stay enabled, and only changed rows change.
// Leo, 2026-11-29: "every now andthen the settings page refreshes. why?"
import { expect, test } from "bun:test";
import type { ListRow, SettingsClient } from "./ops";
import { schema } from "./schema";
import { SettingsStore } from "./store";
import type { ChangeEvent, SettingsTransport } from "./transport";

const KEY = "history.terminalCommands";

function owner() {
  const values = new Map<string, unknown>();
  let connection: ((connected: boolean) => void) | null = null;
  const o = {
    reads: 0,
    values,
    connection(connected: boolean) {
      connection?.(connected);
    },
    transport: {
      async get() {
        o.reads += 1;
        const rows: ListRow[] = schema.rows.map((row) => ({
          key: row.key,
          value: values.has(row.key) ? values.get(row.key) : row.default,
          default: row.default,
          customized: values.has(row.key),
          managed: null,
        }));
        return { rows, snapshot: { revision: o.reads, schema_hash: "", effective: {}, managed: {}, diagnostics: [] } };
      },
      async set(key: string, value: unknown) {
        values.set(key, value);
      },
      async reset(key: string) {
        values.delete(key);
      },
      async subscribe(listener: { changed(event: ChangeEvent): void; connection(connected: boolean): void }) {
        connection = listener.connection;
        return () => {
          connection = null;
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

test("a reconnect inside the grace never greys rows and keeps every row object", async () => {
  const o = owner();
  const store = new SettingsStore(noHost, { transport: o.transport, disconnectGraceMs: 200 });
  await store.start();
  await settle();
  const before = store.getSnapshot();
  const seen: boolean[] = [];
  const off = store.subscribe(() => seen.push(store.getSnapshot().connected));
  const readsBefore = o.reads;
  o.connection(false);
  o.connection(true);
  await settle();
  const after = store.getSnapshot();
  expect(seen.every(Boolean)).toBe(true);
  expect(after.connected).toBe(true);
  expect(o.reads).toBeGreaterThan(readsBefore);
  for (const [key, row] of before.rows) expect(after.rows.get(key)).toBe(row);
  off();
  store.dispose();
});

test("a reconnect re-read changes only the row that changed", async () => {
  const o = owner();
  const store = new SettingsStore(noHost, { transport: o.transport, disconnectGraceMs: 200 });
  await store.start();
  await settle();
  const before = store.getSnapshot();
  o.connection(false);
  o.values.set(KEY, true);
  o.connection(true);
  await settle();
  const after = store.getSnapshot();
  expect(after.rows.get(KEY)?.value).toBe(true);
  expect(after.rows.get(KEY)).not.toBe(before.rows.get(KEY));
  for (const [key, row] of before.rows) if (key !== KEY) expect(after.rows.get(key)).toBe(row);
  store.dispose();
});

test("a link still down past the grace shows down; writes refuse during it", async () => {
  const o = owner();
  const store = new SettingsStore(noHost, { transport: o.transport, disconnectGraceMs: 30 });
  await store.start();
  await settle();
  o.connection(false);
  expect(store.getSnapshot().connected).toBe(true);
  const write = await store.set(KEY, true);
  expect(write.ok).toBe(false);
  // The grace's end is an emit: wait for it, not for a fixed time.
  await new Promise<void>((resolve) => {
    const stop = store.subscribe(() => {
      if (store.getSnapshot().connected) return;
      stop();
      resolve();
    });
  });
  expect(store.getSnapshot().connected).toBe(false);
  o.connection(true);
  await settle();
  expect(store.getSnapshot().connected).toBe(true);
  store.dispose();
});
