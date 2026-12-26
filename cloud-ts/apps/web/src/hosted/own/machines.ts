import { useEffect, useSyncExternalStore } from "react";
import { apiFetch, get, invalidate, post, type Resource, useResource } from "../../api/http.ts";
import { base64, clearKeys, type DeviceKey, enrolledKey, makeKey, markEnrolled } from "./key.ts";
import { closeMacs } from "./mac.ts";

// The person's own machines behind the page's cookie, and this browser as one of them:
//
//   GET  /v1/own/machines                     their Macs that can be reached; 404 while the feature is off
//   POST /v1/own/device {public_key,name,code}  adds this browser, by a join code of a computer already in cmux
//   POST /v1/own/device/revoke {public_key}     takes it off again
//   GET  /v1/own/machines/:id/connect           a circuit (circuit.ts)

export type OwnMachine = { machine: string; name: string; host: string | null; platform: string; peer_key: string; last_heartbeat: number | string | null };

export const useOwnMachines = (): Resource<{ machines: OwnMachine[] }> => useResource("own.machines", () => get<{ machines: OwnMachine[] }>("/v1/own/machines"), 15_000);
/** The platform has the feature on for this person. Off, the page shows no word of it. */
export const ownOn = (r: Resource<unknown>): boolean => !!r.data || r.code === "own.unavailable";

/** The join code in what a person pasted: the whole line of `cmux machine add`, or only the code. */
export const joinCode = (pasted: string): string | null => /(?<![\w-])cmj_[A-Za-z0-9_-]{16,128}(?![\w-])/.exec(pasted)?.[0] ?? null;

// This browser's key: undefined while it is read, null when there is none.
let device: { user: string; key: DeviceKey | null } | null = null;
const listeners = new Set<() => void>();
const setDevice = (next: typeof device) => {
  device = next;
  for (const l of listeners) l();
};
const subscribe = (l: () => void) => {
  listeners.add(l);
  return () => void listeners.delete(l);
};
export function useDevice(user: string): DeviceKey | null | undefined {
  const now = () => (device?.user === user ? device.key : undefined);
  const key = useSyncExternalStore(subscribe, now, now);
  const unread = key === undefined;
  useEffect(() => {
    if (unread) void enrolledKey(user).then((k) => setDevice({ user, key: k }));
  }, [user, unread]);
  return key;
}

/** Adds this browser to the person's machines. Returns why not, in words, or null. */
export async function addBrowser(user: string, code: string, name: string): Promise<string | null> {
  let key: DeviceKey;
  try {
    key = await makeKey(user);
  } catch {
    return "This browser cannot keep a device key. Use a newer browser, and not a private window.";
  }
  const r = await post<{ machine: string }>("/v1/own/device", { public_key: base64(key.publicKey), name, code });
  if (!r.ok) {
    await clearKeys();
    return r.error;
  }
  setDevice({ user, key: await markEnrolled(key) });
  closeMacs(); // one that was waiting for a key starts again
  invalidate("own.machines");
  return null;
}

const REVOKE_MS = 3_000;
/**
 * Ends this browser as a machine of this person: its circuits and its key at once, then its place
 * in their machines. The key is gone also when the platform does not answer.
 */
export async function forgetBrowser(user: string): Promise<void> {
  closeMacs();
  const key = await enrolledKey(user);
  await clearKeys();
  setDevice({ user, key: null });
  if (!key) return;
  // The page may have left the account's scope already, so the account is named here.
  await apiFetch("/v1/own/device/revoke", {
    method: "POST",
    headers: { "content-type": "application/json", "x-cmux-web-user": user },
    body: JSON.stringify({ public_key: base64(key.publicKey) }),
    signal: AbortSignal.timeout(REVOKE_MS),
  }).catch(() => {});
}
