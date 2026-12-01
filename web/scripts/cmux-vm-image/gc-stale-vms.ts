/**
 * Deletes image-pipeline VMs that earlier runs left on the account: every VM named cmuxnp-dev-vmimg-* (bake.ts
 * builders, smoke.ts / large-smoke.ts clones, layer builders) older than --older-hours. Each run deletes its own
 * through its ledger (cleanup.ts), so one still listed hours later belongs to a run that was killed, cancelled or
 * timed out before its cleanup step. Runs before a bake so the bake and its smoke clones get the account's storage.
 *
 * Why: 2026-11-30 09:56Z, Cloud VM image roll run 46389753506's smoke was refused placement ("storage start
 * admission protects 228352 MiB per filesystem for other accounts; minimum available above the start floor is
 * Some(226317) MiB"), and in both reds that morning (also 46394670639) clones came up slowly (createDoneToListening
 * p95 31-40 s). Each leftover VM holds its provisioned disk on the host's filesystem until it is deleted.
 *
 * Only cmuxnp-dev-vmimg- names: no product, lane or production VM can match. A run in flight is never older than
 * the bound (a bake with its smoke takes under 2 h; the default bound is 6 h).
 *
 * Usage (from web/): bun ../images/cmux-vm/gc-stale-vms.ts [--older-hours 6] [--dry-run]
 * Prints STALE_VM_GC found=N removed=N failed=N freed_mib=N.
 */
import { argValue, freestyleApiKey, hasFlag } from "./guest";

export const IMAGE_VM_PREFIX = "cmuxnp-dev-vmimg-";

export type ListedVm = { id: string; name?: string | null; slug?: string | null; state?: string | null; createdAt?: string | null; created_at?: string | null; resources?: { storage?: number | null } | null };

const nameOf = (vm: ListedVm) => vm.name ?? vm.slug ?? "";
const createdOf = (vm: ListedVm) => Date.parse(vm.createdAt ?? vm.created_at ?? "");

/** The VMs to delete: image-pipeline names made before now - olderMs. A VM whose age the list does not say stays. Pure. */
export function planStaleVmGc(all: readonly ListedVm[], options: { olderMs: number; now: number }): ListedVm[] {
  return all.filter((vm) => {
    if (!nameOf(vm).startsWith(IMAGE_VM_PREFIX)) return false;
    const created = createdOf(vm);
    return Number.isFinite(created) && options.now - created > options.olderMs;
  });
}

async function api(path: string, init: RequestInit = {}): Promise<Response> {
  const base = (process.env.FREESTYLE_API_URL?.trim() || "https://api.freestyle.sh").replace(/\/$/, "");
  return fetch(`${base}${path}`, { ...init, headers: { Authorization: `Bearer ${freestyleApiKey()}`, "Content-Type": "application/json", ...(init.headers ?? {}) } });
}

async function listVms(): Promise<ListedVm[]> {
  const all: ListedVm[] = [];
  for (let offset = 0; offset < 100_000; offset += 100) {
    const res = await api(`/v5/vms?limit=100&offset=${offset}`);
    if (!res.ok) throw new Error(`GET /v5/vms answered ${res.status}: ${(await res.text()).slice(0, 200)}`);
    const body = (await res.json()) as { vms?: ListedVm[]; totalCount?: number } | ListedVm[];
    const page = Array.isArray(body) ? body : (body.vms ?? []);
    all.push(...page);
    const total = Array.isArray(body) ? undefined : body.totalCount;
    if (page.length < 100 || (total !== undefined && all.length >= total)) break;
  }
  return all;
}

export async function main(argv = process.argv): Promise<number> {
  const olderHours = Number(argValue("--older-hours", argv) ?? "6");
  if (!(olderHours >= 2)) throw new Error("--older-hours must be at least 2 (a bake in flight is younger)");
  const all = await listVms();
  const remove = planStaleVmGc(all, { olderMs: olderHours * 3600_000, now: Date.now() });
  let failed = 0;
  let freed = 0;
  for (const vm of remove) {
    const label = `${vm.id} ${nameOf(vm)} (${vm.state ?? "?"}, made ${vm.createdAt ?? vm.created_at})`;
    if (hasFlag("--dry-run", argv)) {
      console.log(`would delete ${label}`);
      continue;
    }
    const res = await api(`/v5/vms/${encodeURIComponent(vm.id)}`, { method: "DELETE" });
    if (res.ok || res.status === 404) {
      freed += Number(vm.resources?.storage ?? 0);
      console.log(`deleted ${label}`);
    } else {
      failed++;
      console.error(`could not delete ${label}: ${res.status} ${(await res.text()).slice(0, 200)}`);
    }
  }
  console.log(`STALE_VM_GC listed=${all.length} found=${remove.length} removed=${hasFlag("--dry-run", argv) ? 0 : remove.length - failed} failed=${failed} freed_mib=${freed}`);
  return failed ? 1 : 0;
}
