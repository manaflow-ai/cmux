import { expect, test } from "bun:test";
import { PasswordOps } from "./types";
import { PasswordsStore } from "./store";
import type { PageClient } from "../shared/pageClient";

test("PasswordsStore ignores stale copy/export completions after profile switch and drops reloads after stop", async () => {
  const pending = new Map<string, Array<{ resolve: (v: unknown) => void; reject: (e: Error) => void }>>();
  let stateCalls = 0;
  const client = {
    call: (op: string) => {
      if (op === PasswordOps.state) {
        stateCalls += 1;
        return new Promise((resolve, reject) => {
          const list = pending.get(op) ?? [];
          list.push({ resolve, reject });
          pending.set(op, list);
        });
      }
      if (op === PasswordOps.copy || op === PasswordOps.export) {
        return new Promise((resolve, reject) => {
          const list = pending.get(op) ?? [];
          list.push({ resolve, reject });
          pending.set(op, list);
        });
      }
      return Promise.resolve({ passwords: [], passkeys: [], exceptions: [] });
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  } as unknown as PageClient;

  const store = new PasswordsStore(client);
  const stop = store.subscribe(() => {});
  await Promise.resolve();
  await Promise.resolve();

  // Start a copy on profile "default", then switch to "work" and back to "default" before copy settles.
  const row = {
    id: "1",
    site: "example.com",
    url: "https://example.com",
    username: "ada",
    created: null,
    last_used: null,
    times_used: 0,
    weak: false,
    reused: false,
  };
  const copyPromise = store.copy(row);
  await Promise.resolve();
  store.setProfile("work");
  store.setProfile("default");
  pending.get(PasswordOps.copy)![0]!.resolve({});
  await copyPromise;
  expect(store.getSnapshot().notice).toBeUndefined();

  // Stopping the store invalidates in-flight reloads and export notices.
  const exportPromise = store.exportAll();
  await Promise.resolve();
  const callsBeforeStop = stateCalls;
  stop();
  pending.get(PasswordOps.export)![0]!.reject(Object.assign(new Error("gone"), { code: "passwords.unavailable" }));
  await exportPromise;
  expect(store.getSnapshot().notice).toBeUndefined();
  expect(stateCalls).toBe(callsBeforeStop);

  // Settling an earlier reload after stop must not mutate snapshot connection to connected.
  const lastState = pending.get(PasswordOps.state)!.at(-1)!;
  lastState.resolve({
    profiles: [{ id: "default", name: "Default" }],
    profile: "default",
    sections: { passwords: false, passkeys: false, exceptions: false, export: false },
  });
  await Promise.resolve();
  await Promise.resolve();
  expect(store.getSnapshot().connection).not.toBe("connected");
});

test("PasswordsStore ignores stale importFromFiles failures and completions after switching profiles", async () => {
  const pending: Array<{ resolve: (v: unknown) => void; reject: (e: Error) => void }> = [];
  const client = {
    call: (op: string) => {
      if (op === "cmux.app.action.run") {
        return new Promise((resolve, reject) => {
          pending.push({ resolve, reject });
        });
      }
      if (op === PasswordOps.state) {
        return Promise.resolve({
          profiles: [
            { id: "default", name: "Default" },
            { id: "work", name: "Work" },
          ],
          profile: "default",
          sections: { passwords: false, passkeys: false, exceptions: false, export: false },
        });
      }
      return Promise.resolve({});
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  } as unknown as PageClient;

  const store = new PasswordsStore(client);
  const stop = store.subscribe(() => {});
  await Promise.resolve();
  await Promise.resolve();

  // Start importFromFiles on "default", then switch to "work": stale failure must not set a notice on "work".
  const first = store.importFromFiles();
  await Promise.resolve();
  store.setProfile("work");
  pending[0]!.reject(new Error("import failed"));
  await first;
  expect(store.getSnapshot().notice).toBeUndefined();

  // Start importFromFiles on "work", switch back to "default", trigger a real failure on "default",
  // then resolve the stale "work" import: it must not clear "default"'s active failure notice.
  const stale = store.importFromFiles();
  await Promise.resolve();
  store.setProfile("default");
  const current = store.importFromFiles();
  await Promise.resolve();
  pending[2]!.reject(new Error("default failure"));
  await current;
  expect(store.getSnapshot().notice?.kind).toBe("failed");

  pending[1]!.resolve({});
  await stale;
  expect(store.getSnapshot().notice?.kind).toBe("failed");
  stop();
});
