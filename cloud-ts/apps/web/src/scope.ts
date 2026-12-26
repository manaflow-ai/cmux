import { HOSTED } from "./mode.ts";

// Whose data this page shows, and this browser's storage for it. The hosted app keeps everything
// under the account and the team, so two accounts in one browser never see each other's lists,
// transcripts or drafts. Before the account is known nothing is read and nothing is written. The
// local app has one account at a time and keeps the plain names.

export type KV = Pick<Storage, "getItem" | "setItem" | "removeItem">;
export type Listed = Pick<Storage, "removeItem"> & { readonly length: number; key(i: number): string | null };
export type Scope = { user: string; team: string };

/** Everything this app keeps in a browser starts with this. */
export const OWN = "cloud-ts.";

/** An id as one part of a name: no dot, so that one account's names never start another's. */
const part = (id: string) => encodeURIComponent(id).replaceAll(".", "%2E");
export const userPrefix = (user: string): string => `${OWN}u.${part(user)}.`;
export const scopePrefix = (s: Scope): string => `${userPrefix(s.user)}${part(s.team)}.`;

let scope: Scope | null = null;
export function enterScope(s: Scope | null): void {
  scope = s;
}
/** The team every request and socket of the hosted app names. */
export const scopeTeam = (): string | null => scope?.team ?? null;
/** The account this page was opened for. The host refuses a request whose cookie is another's. */
export const scopeUser = (): string | null => scope?.user ?? null;

function scoped(base: () => Storage): KV {
  const name = (key: string) => (HOSTED ? scope && scopePrefix(scope) + key : key);
  return {
    getItem(key) {
      const at = name(key);
      return at === null ? null : base().getItem(at);
    },
    setItem(key, value) {
      const at = name(key);
      if (at !== null) base().setItem(at, value);
    },
    removeItem(key) {
      const at = name(key);
      if (at !== null) base().removeItem(at);
    },
  };
}
export const localKv: KV = scoped(() => localStorage);
export const sessionKv: KV = scoped(() => sessionStorage);

/** Removes every name of this app that `keep` does not want. */
export function dropSaved(stores: Listed[], keep: (key: string) => boolean = () => false): void {
  for (const store of stores) {
    const keys: string[] = [];
    for (let i = 0; i < store.length; i++) keys.push(store.key(i) ?? "");
    for (const key of keys) if (key.startsWith(OWN) && !keep(key)) store.removeItem(key);
  }
}
