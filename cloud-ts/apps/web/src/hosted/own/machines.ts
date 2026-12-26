import { useEffect, useSyncExternalStore } from "react";
import { apiFetch, get, invalidate, post, type Resource, useResource } from "../../api/http.ts";
import { userPrefix } from "../../scope.ts";
import { base64, clearKeys, type DeviceKey, enrolledKey, makeKey, markEnrolled } from "./key.ts";
import { closeMacs } from "./mac.ts";

// The person's own machines behind the page's cookie, and this browser as one of them:
//
//   GET  /v1/own/machines                     their Macs that can be reached; 404 while the feature is off
//   GET  /v1/own/device                       the browsers they added
//   POST /v1/own/device {public_key,name}     adds this browser, on a sign-in of the last ten minutes
//   POST /v1/own/device/revoke {public_key}   takes one off again
//   GET  /v1/own/machines/:id/connect           a circuit (circuit.ts)

export type OwnMachine = { machine: string; name: string; host: string | null; platform: string; peer_key: string; last_heartbeat: number | string | null };

export const useOwnMachines = (): Resource<{ machines: OwnMachine[] }> => useResource("own.machines", () => get<{ machines: OwnMachine[] }>("/v1/own/machines"), 15_000);
/** The platform has the feature on for this person. Off, the page shows no word of it. */
export const ownOn = (r: Resource<unknown>): boolean => !!r.data || r.code === "own.unavailable";

export type Browser = { public_key: string; name: string; added_at: number; last_used_at: number | null };
export const useBrowsers = (): Resource<{ browsers: Browser[] }> => useResource("own.browsers", () => get<{ browsers: Browser[] }>("/v1/own/device"), 15_000);
const FRESH_MS = 60_000;
/** The person took this browser off from another one, or its time ran out. A list read before it was added says nothing. */
export const removedHere = (browsers: Browser[] | undefined, key: DeviceKey): boolean =>
  !!browsers && Date.now() - (key.enrolledAt ?? 0) > FRESH_MS && !browsers.some((b) => b.public_key === base64(key.publicKey));

// The server adds a browser only just after a real sign-in. The person goes there and comes back to
// this page as a new one, which then goes on by itself, once: this is how it knows.
const RESUME_MS = 10 * 60_000;
const resumeKey = (user: string) => `${userPrefix(user)}own.adding`;
export const resumeAfterSignIn = (user: string): void => sessionStorage.setItem(resumeKey(user), String(Date.now()));
export function takeResume(user: string): boolean {
  const at = Number(sessionStorage.getItem(resumeKey(user)));
  sessionStorage.removeItem(resumeKey(user));
  return Date.now() - at < RESUME_MS;
}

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

export type Added = { k: "added" } | { k: "sign-in" } | { k: "no"; error: string };
/** Adds this browser to the person's machines. `sign-in`: the server wants a new sign-in first. */
export async function addBrowser(user: string, name: string): Promise<Added> {
  let key: DeviceKey;
  try {
    key = await makeKey(user);
  } catch {
    return { k: "no", error: "This browser cannot keep a device key. Use a newer browser, and not a private window." };
  }
  const r = await post<{ machine: string }>("/v1/own/device", { public_key: base64(key.publicKey), name });
  if (!r.ok) {
    await clearKeys();
    return r.code === "own.sign_in_again" ? { k: "sign-in" } : { k: "no", error: r.error };
  }
  setDevice({ user, key: await markEnrolled(key) });
  closeMacs(); // one that was waiting for a key starts again
  invalidate("own.");
  return { k: "added" };
}

/** Takes another browser of the person off. */
export const removeBrowser = async (public_key: string) => {
  const r = await post<{ ok: true }>("/v1/own/device/revoke", { public_key });
  invalidate("own.browsers");
  return r;
};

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
