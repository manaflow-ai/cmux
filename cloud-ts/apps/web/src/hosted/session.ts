import { CloudClient, type LiveSocket } from "@cloud-ts/client";
import type { MachineInfo, ThreadInfo } from "@cloud-ts/protocol";
import { checked, get, setAccountCheck, setUnauthorizedHandler } from "../api/http.ts";
import { retryMs } from "../retry.ts";
import { dropSaved, enterScope, localKv, scopePrefix } from "../scope.ts";
import { setStore, stopSaving, Store } from "../store.ts";
import { closeStreams } from "../terminals.tsx";
import { type Account, ACCOUNT_KEY, askAccount, chooseTeam, signedOut, signInUrl, signOut, takeOver } from "./account.ts";
import { clearKeys } from "./own/key.ts";
import { closeMacs } from "./own/mac.ts";
import { forgetBrowser } from "./own/machines.ts";
import { type Actions, setLink } from "./state.ts";

// One account in one team, from its first list to its end.

let live: LiveSocket | null = null;
let running: { user: string; team: string } | null = null;

/** Ends everything that shows or saves this account's data. */
function halt(): void {
  stopSaving();
  live?.close();
  live = null;
  closeStreams();
  closeMacs();
  enterScope(null);
  running = null;
}
/** The session is over: nothing of it runs or is saved from here on. */
export function end(): void {
  halt();
  // Signed out here or elsewhere: the device key goes too. A session that only ran out keeps it.
  if (localStorage.getItem(ACCOUNT_KEY) === null) void clearKeys();
  signedOut(localStorage, sessionStorage);
}
/** Another tab signed out, or in as somebody else: this one must not go on with the old account. */
export function onElsewhere(e: Pick<StorageEvent, "key" | "newValue">): void {
  if (running && (e.key === null || (e.key === ACCOUNT_KEY && e.newValue !== running.user))) restart("/");
}
/** Starts this page again from nothing, for another account or team: no transcript of the old one stays in memory. */
function restart(path = location.pathname + location.search): void {
  halt();
  location.replace(path);
}

/** Starts the lists, the live socket and the saved copies for one account in one team. `out`: the session is over. */
export function begin(account: Account, team: string, out: () => void): Actions {
  const user = account.user.id;
  takeOver(account, localStorage, sessionStorage);
  void clearKeys(user);
  enterScope({ user, team });
  running = { user, team };
  setUnauthorizedHandler(out);
  setAccountCheck(() => recheck(out));
  const client = new CloudClient({
    baseUrl: location.origin,
    team,
    as: user,
    retryMs,
    fetch: (async (...a: Parameters<typeof fetch>) => checked(await fetch(...a))) as typeof fetch,
  });
  const store: Store = new Store(
    {
      send: (m) => live?.send(m),
      createThread: (req) => client.createThread(req),
      lists: async () => {
        const [threads, machines] = await Promise.all([get<{ threads: ThreadInfo[] }>("/v1/threads"), get<{ machines: MachineInfo[] }>("/v1/machines")]);
        if (threads.ok && machines.ok) {
          setLink({ refused: undefined });
          return { threads: threads.data.threads, machines: machines.data.machines };
        }
        const bad = !threads.ok ? threads : (machines as Extract<typeof machines, { ok: false }>);
        if (!bad.unauthorized) setLink({ refused: { code: bad.code, error: bad.error } });
        return null;
      },
    },
    localKv,
  );
  setStore(store);
  let dropped = false;
  live = client.live(
    (m) => store.receive(m),
    (state) => {
      setLink({ state });
      // A dropped socket or a refused dial can be the end of the session, or another account's
      // cookie, and a browser does not say so. The dials wait longer each time, and so does this.
      if (state === "closed") {
        void recheck(out);
        dropped = true;
      } else if (dropped) {
        dropped = false;
        void store.refreshLists();
      }
    },
  );
  store.start();
  return {
    account,
    team,
    switchTeam(id) {
      if (id === team) return;
      chooseTeam(user, id, localStorage);
      restart("/");
    },
    async signOut() {
      halt();
      // Other tabs hear this and close what they hold. Then this browser's own device goes, while the cookie still lets it.
      dropSaved([localStorage, sessionStorage]);
      await forgetBrowser(user);
      const done = await signOut(localStorage, sessionStorage);
      if (done) location.replace("/");
      return done;
    },
    /** The same person proves who they are again, and comes back here. The session ends first: with it, the sign-in would ask nothing. */
    async signInAgain() {
      const done = await fetch("/auth/sign-out", { method: "POST" }).then(
        (r) => r.ok,
        () => false,
      );
      if (!done) return false;
      const back = signInUrl(location);
      halt();
      location.replace(back);
      return true;
    },
    clearSaved() {
      const mine = scopePrefix({ user, team });
      stopSaving();
      dropSaved([localStorage, sessionStorage], (key) => !key.startsWith(mine));
      restart();
    },
  };
}

let checking: Promise<boolean> | null = null;
/**
 * Asks again who is signed in: another tab may have signed out, or in as somebody else. True when
 * this page is over. Whoever asks while an answer is on its way gets that answer.
 */
export function recheck(out: () => void): Promise<boolean> {
  if (!running) return Promise.resolve(true);
  return (checking ??= ask(out).finally(() => (checking = null)));
}
async function ask(out: () => void): Promise<boolean> {
  const mine = running;
  const asked = await askAccount();
  if (!mine || running !== mine) return true;
  if (asked.k === "out") out();
  else if (asked.k === "in" && (asked.account.user.id !== mine.user || !asked.account.teams.some((t) => t.id === mine.team))) restart("/");
  return running !== mine;
}
