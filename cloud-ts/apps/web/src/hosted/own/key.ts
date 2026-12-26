// This browser's device key for the person's own machines. WebCrypto makes it and never gives the
// private half to a script (`extractable: false`): the page can only ask for an X25519 agreement
// with it. IndexedDB keeps the key object for this origin until the person signs out.

export type DeviceKey = {
  user: string;
  privateKey: CryptoKey;
  /** 32 bytes, raw. */
  publicKey: Uint8Array<ArrayBuffer>;
  /** When the platform took this browser; null while it was only asked. */
  enrolledAt: number | null;
};
export interface KeyStore {
  get(user: string): Promise<DeviceKey | undefined>;
  put(key: DeviceKey): Promise<void>;
  /** Removes every key, or every key but this person's. */
  clear(but?: string): Promise<void>;
}

const NAME = "cloud-ts.own";
const TABLE = "device";
const done = <T>(ask: IDBRequest<T>): Promise<T> =>
  new Promise((resolve, reject) => {
    ask.onsuccess = () => resolve(ask.result);
    ask.onerror = () => reject(ask.error);
  });
async function table<T>(mode: IDBTransactionMode, use: (t: IDBObjectStore) => Promise<T>): Promise<T> {
  const opening = indexedDB.open(NAME, 1);
  opening.onupgradeneeded = () => opening.result.createObjectStore(TABLE, { keyPath: "user" });
  const db = await done(opening);
  try {
    return await use(db.transaction(TABLE, mode).objectStore(TABLE));
  } finally {
    db.close();
  }
}
const inBrowser: KeyStore = {
  get: (user) => table("readonly", (t) => done(t.get(user) as IDBRequest<DeviceKey | undefined>)),
  put: (key) => table("readwrite", async (t) => void (await done(t.put(key)))),
  clear: (but) =>
    table("readwrite", async (t) => {
      if (but === undefined) return void (await done(t.clear()));
      for (const user of await done(t.getAllKeys())) if (user !== but) await done(t.delete(user));
    }),
};

let store = inBrowser;
/** For tests, which have no IndexedDB. */
export const useKeyStore = (other: KeyStore): void => void (store = other);

/** This person's key, when the platform took it. */
export async function enrolledKey(user: string): Promise<DeviceKey | null> {
  const key = await store.get(user).catch(() => undefined);
  return key?.enrolledAt ? key : null;
}
/** A new key for this person, in place of any other. */
export async function makeKey(user: string): Promise<DeviceKey> {
  const pair = (await crypto.subtle.generateKey({ name: "X25519" }, false, ["deriveBits"])) as CryptoKeyPair;
  const publicKey = new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey));
  const key = { user, privateKey: pair.privateKey, publicKey, enrolledAt: null };
  await store.put(key);
  return key;
}
export async function markEnrolled(key: DeviceKey): Promise<DeviceKey> {
  const next = { ...key, enrolledAt: Date.now() };
  await store.put(next);
  return next;
}
export const clearKeys = (but?: string): Promise<void> => store.clear(but).catch(() => {});

/** X25519 of this browser's key and `peer`. */
export async function agree(key: DeviceKey, peer: Uint8Array): Promise<Uint8Array<ArrayBuffer>> {
  const theirs = await crypto.subtle.importKey("raw", new Uint8Array(peer), { name: "X25519" }, false, []);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: "X25519", public: theirs }, key.privateKey, 256));
}

export const base64 = (bytes: Uint8Array): string => {
  let s = "";
  for (let i = 0; i < bytes.length; i += 8192) s += String.fromCharCode(...bytes.subarray(i, i + 8192));
  return btoa(s);
};
export const base64Url = (bytes: Uint8Array): string => base64(bytes).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
export const unbase64 = (text: string): Uint8Array<ArrayBuffer> => Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
