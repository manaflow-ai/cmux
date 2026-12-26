import { createContext, useContext, useSyncExternalStore } from "react";
import type { Account } from "./account.ts";

// What the shell draws besides the lists: the connection, and why the lists did not come.

export type Link = { state: "opening" | "open" | "closed"; refused?: { code?: string; error: string } };

let link: Link = { state: "opening" };
const listeners = new Set<() => void>();
export function setLink(patch: Partial<Link>): void {
  link = { ...link, ...patch };
  for (const l of listeners) l();
}
const subscribe = (l: () => void) => {
  listeners.add(l);
  return () => void listeners.delete(l);
};
const now = () => link;
export const useLink = (): Link => useSyncExternalStore(subscribe, now, now);

export type Actions = { account: Account; team: string; switchTeam(id: string): void; signOut(): Promise<boolean>; signInAgain(): Promise<boolean>; clearSaved(): void };
export const SessionContext = createContext<Actions | null>(null);
export const useSession = (): Actions => useContext(SessionContext)!;
