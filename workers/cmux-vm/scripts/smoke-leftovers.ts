/**
 * What earlier service smokes left in their team, cleared before the next one creates a machine.
 *
 * The team's quota counts ownership rows. A row whose machine the provider already deleted (autoDeleteSeconds) goes away
 * only when the team lists its machines (src/handlers/vms.ts listVms), and the smoke stopped at its create, before it
 * ever listed: from 2026-12-12 at the latest every production run answered "limit of 20 VMs" and tested nothing after.
 * So the list alone clears those rows. A machine that still exists is deleted only when the smoke made it.
 */
import type { Answer } from "./create-retry.ts";

/** No running smoke is this old: its job ends after 25 minutes, and its machine deletes itself an hour after a pause. */
export const LEFTOVER_MIN_AGE_MS = 60 * 60_000;
/** Machines one run deletes at most; the next run goes on. */
export const LEFTOVER_MAX_DELETES = 5;

export type Machine = { readonly id: string; readonly displayName: string | null; readonly createdAt: string; readonly labels: Readonly<Record<string, string>> };

/** Made by the service smoke: both labels it sets and the name it gives, all three. */
export const madeBySmoke = (vm: Machine): boolean =>
  vm.labels["role"] === "chief" && vm.labels["purpose"] === "smoke" && /^smoke chief (\d+|local-\d+)$/.test(vm.displayName ?? "");

const ageMs = (vm: Machine, now: number): number => now - Date.parse(vm.createdAt);

/** The smoke's own machines older than LEFTOVER_MIN_AGE_MS, oldest first, at most LEFTOVER_MAX_DELETES. An unreadable date is never old. */
export const leftovers = (machines: ReadonlyArray<Machine>, now: number): ReadonlyArray<Machine> =>
  machines
    .filter((vm) => madeBySmoke(vm) && /^vm_[0-9a-z]{26}$/.test(vm.id) && ageMs(vm, now) >= LEFTOVER_MIN_AGE_MS)
    .sort((a, b) => Date.parse(a.createdAt) - Date.parse(b.createdAt))
    .slice(0, LEFTOVER_MAX_DELETES);

const hours = (ms: number): string => `${(ms / 3_600_000).toFixed(1)} h`;

/** Prints the team's machines (count and age, no names) and then deletes the leftovers. A failed delete is printed, never thrown. */
export const clearLeftovers = async (
  machines: ReadonlyArray<Machine>,
  remove: (id: string) => Promise<Answer>,
  options: { readonly now?: number; readonly log?: (line: string) => void } = {},
): Promise<number> => {
  const now = options.now ?? Date.now();
  const log = options.log ?? ((line: string) => console.log(line));
  const own = machines.filter(madeBySmoke);
  const ages = own.map((vm) => ageMs(vm, now)).filter(Number.isFinite);
  log(`    machines in the service team: ${machines.length}, made by this smoke: ${own.length}${ages.length === 0 ? "" : `, oldest ${hours(Math.max(...ages))}`}`);
  const old = leftovers(machines, now);
  log(`    leftovers to delete: ${old.length} (the smoke's own, older than ${hours(LEFTOVER_MIN_AGE_MS)}, at most ${LEFTOVER_MAX_DELETES} a run)`);
  let deleted = 0;
  for (const vm of old) {
    const answer = await remove(vm.id).catch((error: unknown): Answer => ({ status: 0, body: String(error) }));
    if (answer.status === 204 || answer.status === 404) deleted += 1;
    log(`    leftover ${vm.id}, ${hours(ageMs(vm, now))} old: ${answer.status === 0 ? "no answer" : answer.status}`);
  }
  return deleted;
};
