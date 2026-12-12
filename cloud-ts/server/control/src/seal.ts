import type { FeatureCtx } from "./features/types.ts";

// Secrets a feature holds only in memory (a person's own GitHub or model login), kept across a memory drop.
//
// A long-lived process holds such a secret until it restarts, and the person sends it again after that. A
// runtime that drops memory whenever it is idle (edge) would lose it within seconds. So where the deployment
// sets CLOUD_TS_SEAL_KEY (a secret of the deployment, never stored with the data), the value is also written
// to SQL, encrypted with AES-256-GCM under a key derived from it. Without the key nothing is written and the
// secret lives in memory only, as before: the feature's own "send it again" path covers a loss.
//
// The key is derived per store name, so one store's rows cannot be read as another's. The row key is bound in
// as additional data, so a row cannot be moved to another key.

export type Sealed<T> = {
  /** Whether values are written at all (the deployment set a key). */
  readonly on: boolean;
  /** Every stored value that still opens. Rows that do not (the key changed) are dropped. */
  load(): Promise<Map<string, T>>;
  /** Store (or replace) in the background; memory stays the source of truth. */
  put(k: string, v: T): void;
  del(k: string): void;
  clear(): void;
};

const enc = new TextEncoder();
const dec = new TextDecoder();
const b64 = (b: Uint8Array) => btoa(String.fromCharCode(...b));
const unb64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

export function sealed<T>(ctx: FeatureCtx, name: string): Sealed<T> {
  const secret = ctx.env.CLOUD_TS_SEAL_KEY;
  if (!secret) return { on: false, load: async () => new Map(), put() {}, del() {}, clear() {} };
  ctx.sql.exec("CREATE TABLE IF NOT EXISTS sealed (store TEXT NOT NULL, k TEXT NOT NULL, v TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (store, k)) WITHOUT ROWID");
  let key: Promise<CryptoKey> | null = null;
  const keyOf = () =>
    (key ??= crypto.subtle
      .importKey("raw", enc.encode(secret), "HKDF", false, ["deriveKey"])
      .then((base) =>
        crypto.subtle.deriveKey({ name: "HKDF", hash: "SHA-256", salt: enc.encode("cloud-ts sealed"), info: enc.encode(name) }, base, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]),
      ));
  /** Writes of one key land in the order they were asked for. */
  const order = new Map<string, Promise<void>>();
  const after = (k: string, f: () => Promise<void> | void) => {
    const p = (order.get(k) ?? Promise.resolve()).then(f).catch(() => {});
    order.set(k, p);
    ctx.waitUntil(p);
    void p.then(() => order.get(k) === p && order.delete(k));
  };
  return {
    on: true,
    async load() {
      const out = new Map<string, T>();
      const k = await keyOf();
      for (const r of ctx.sql.all<{ k: string; v: string }>("SELECT k, v FROM sealed WHERE store = ?", name)) {
        try {
          const raw = unb64(r.v);
          const plain = await crypto.subtle.decrypt({ name: "AES-GCM", iv: raw.subarray(0, 12), additionalData: enc.encode(r.k) }, k, raw.subarray(12));
          out.set(r.k, JSON.parse(dec.decode(plain)) as T);
        } catch {
          ctx.sql.run("DELETE FROM sealed WHERE store = ? AND k = ?", name, r.k);
        }
      }
      return out;
    },
    put(k, v) {
      after(k, async () => {
        const iv = crypto.getRandomValues(new Uint8Array(12));
        const box = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: enc.encode(k) }, await keyOf(), enc.encode(JSON.stringify(v))));
        const raw = new Uint8Array(12 + box.length);
        raw.set(iv);
        raw.set(box, 12);
        ctx.sql.run("INSERT OR REPLACE INTO sealed (store, k, v, at) VALUES (?, ?, ?, ?)", name, k, b64(raw), Date.now());
      });
    },
    del(k) {
      after(k, () => ctx.sql.run("DELETE FROM sealed WHERE store = ? AND k = ?", name, k));
    },
    clear() {
      ctx.sql.run("DELETE FROM sealed WHERE store = ?", name);
    },
  };
}
