import { dropSaved, type Listed, OWN, userPrefix } from "../scope.ts";

// Who is signed in to the hosted app. The origin answers `GET /auth/me` from its cookie, and
// `/auth/sign-in` and `/auth/sign-out` are its too: this page never sees a credential.

export type Team = { id: string; name: string; personal: boolean };
export type Account = { user: { id: string; email: string; name: string }; teams: Team[]; defaultTeam: string };
export type Asked = { k: "in"; account: Account } | { k: "out" } | ({ k: "down" } & Down);
/** Why the app did not open, for the person. `signIn`: a new sign-in is the likely way on. `reason`: what to quote to support. */
export type Down = { title: string; error: string; reason?: string; signIn?: boolean };

const obj = (v: unknown): Record<string, unknown> => (v && typeof v === "object" ? (v as Record<string, unknown>) : {});
const text = (v: unknown): string => (typeof v === "string" ? v : "");

/** The account of an answer, or null when it is not one: a page must not go on with half an account. */
export function readAccount(j: unknown): Account | null {
  const a = obj(j);
  const user = obj(a.user);
  if (!text(user.id) || !Array.isArray(a.teams)) return null;
  const teams = a.teams.map(obj).flatMap((t) => (text(t.id) ? [{ id: text(t.id), name: text(t.name) || "Team", personal: t.personal === true }] : []));
  return { user: { id: text(user.id), email: text(user.email), name: text(user.name) }, teams, defaultTeam: text(a.defaultTeam) };
}

const SIGNED_IN = "You are signed in, but your teams did not load";
const WHY: Record<string, Omit<Down, "reason">> = {
  "cloud_web.teams_refused": {
    title: SIGNED_IN,
    error: "cmux did not accept this sign-in when the page asked for your teams. Sign in again. If you come back here, the fault is with cmux and not your account.",
    signIn: true,
  },
  "cloud_web.teams_unavailable": { title: SIGNED_IN, error: "cmux did not answer with the list of your teams. Try again in a minute." },
  "cloud_web.sign_in_unavailable": { title: "Your sign-in could not be checked", error: "The sign-in service did not answer. Try again in a minute." },
};
const UNREACHED = "cmux Cloud cannot be reached";
/** An answer that is no account, in words. A code this page does not know keeps its status and code. */
function whyDown(status: number, body: unknown): Down {
  const code = text(obj(body).code);
  const known = Object.hasOwn(WHY, code) ? WHY[code]! : { title: UNREACHED, error: "The server did not say who is signed in. Try again in a minute." };
  return { ...known, reason: code ? `${status} ${code}` : `${status}` };
}

export async function askAccount(): Promise<Asked> {
  try {
    const r = await fetch("/auth/me", { headers: { accept: "application/json" }, cache: "no-store" });
    if (r.status === 401) return { k: "out" };
    const body: unknown = await r.json().catch(() => null);
    const account = r.ok ? readAccount(body) : null;
    return account ? { k: "in", account } : { k: "down", ...whyDown(r.status, body) };
  } catch {
    return { k: "down", title: UNREACHED, error: "The server did not answer. Check your connection and try again." };
  }
}

const MOST_RETURN = 1024;
/**
 * Where to come back to after the sign-in: this page, as a path of this origin. Anything a
 * browser could read as another host, a sign-in address, and a credential in the query are left out.
 */
export function returnTo(at: { pathname: string; search: string }): string {
  const query = new URLSearchParams(at.search);
  query.delete("token");
  const search = query.toString();
  const path = at.pathname + (search ? `?${search}` : "");
  const odd = !path.startsWith("/") || path.startsWith("//") || /[\\\x00-\x20\x7f]/.test(path) || path.length > MOST_RETURN;
  return odd || /^\/(auth|v1)(\/|$)/.test(at.pathname) ? "/" : path;
}
export const signInUrl = (at: { pathname: string; search: string }): string => `/auth/sign-in?return_to=${encodeURIComponent(returnTo(at))}`;

// ---------- what this browser keeps of accounts ----------

type Store = Listed & Pick<Storage, "getItem" | "setItem">;
/** The account that last opened the app in this browser. Other tabs hear of a change. */
export const ACCOUNT_KEY = `${OWN}account`;
const teamKey = (user: string) => `${userPrefix(user)}team`;

/** The team to act in: the one this person chose here if they are still in it, else the server's. */
export function chosenTeam(a: Account, kept: Pick<Storage, "getItem">): string | null {
  const has = (id: string | null) => !!id && a.teams.some((t) => t.id === id);
  const saved = kept.getItem(teamKey(a.user.id));
  if (has(saved)) return saved;
  return has(a.defaultTeam) ? a.defaultTeam : (a.teams[0]?.id ?? null);
}
export const chooseTeam = (user: string, team: string, kept: Pick<Storage, "setItem">): void => kept.setItem(teamKey(user), team);

/** Another account opened the app: what the one before it left in this browser goes. */
export function takeOver(a: Account, local: Store, session: Store): void {
  const mine = userPrefix(a.user.id);
  // The name is written over, never removed first: other tabs hear a removal as a sign-out, start
  // again, and would remove it for this one in turn.
  dropSaved([local, session], (key) => key === ACCOUNT_KEY || key.startsWith(mine));
  local.setItem(ACCOUNT_KEY, a.user.id);
}

/**
 * Nobody is signed in. After a sign-out the account's name is gone from here, and then nothing
 * of it may stay in this tab. A session that only ran out keeps the person's drafts for them.
 */
export function signedOut(local: Store, session: Store): void {
  if (local.getItem(ACCOUNT_KEY) === null) dropSaved([local, session]);
}

/** Ends the session. The lists, transcripts and drafts go first, whatever the server answers. */
export async function signOut(local: Store, session: Store): Promise<boolean> {
  dropSaved([local, session]);
  try {
    return (await fetch("/auth/sign-out", { method: "POST" })).ok;
  } catch {
    return false;
  }
}
