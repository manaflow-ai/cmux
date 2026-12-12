/**
 * Customer address reserve (lane cloud-control-plane-users, gap A). Leo: "We should ensure new users can start Cloud
 * chats reliably even when we're running hundreds of agents ourselves."
 *
 * Where the environment's provider team has a default network that every VM outside a private network shares
 * (PROVIDER_DEFAULT_NETWORK_ADDRESSES, the census's `default` network), our own tenants, spares made ahead of anyone
 * asking and customers all draw from it; on 2026-11-28 a shared /24 was 254/254 and nothing on it could start. This
 * keeps the last share of it (`ratio`, CUSTOMER_ADDRESS_RESERVE, default 20%) for customers: a create that would take an
 * address from it is refused, with reason `address_reserve`, when it is ours (a MANAFLOW_TEAM_TENANT_IDS tenant) or a
 * spare. A customer's create is never refused here; a resume never takes a new address and never asks.
 *
 * The free count comes from the last address census (src/upstream/address-census.ts, every cron pass), less every
 * create admitted since it. A census older than STALE_AFTER_MS, or none, or one with no `default` network (the
 * variable unset), refuses nothing: this never blocks on a number it does not have. The refusal is the queue's retryable 503, so the caller retries after the next census.
 */
import type { AddressCensus } from "../upstream/address-census.ts";

/** The cron runs every 5 minutes; three missed passes and the census is too old to refuse anything on. */
export const STALE_AFTER_MS = 15 * 60_000;
const CENSUS_EVERY_MS = 5 * 60_000;
export const DEFAULT_CUSTOMER_ADDRESS_RESERVE = 0.2;

interface Room { readonly free: number; readonly capacity: number; readonly atMs: number }

export interface ReserveRefusal { readonly retryAfterMs: number; readonly free: number; readonly reserve: number }

/** The default network's room from a census, or null when the census could not read it. */
export const roomOf = (census: AddressCensus): Room | null => {
  const network = census.networks?.find((x) => x.id === "default");
  const atMs = Date.parse(census.at);
  if (network === undefined || !Number.isFinite(atMs)) return null;
  return { free: Math.max(0, network.capacity - network.held), capacity: network.capacity, atMs };
};

export class AddressReserve {
  private room: Room | null = null;
  /** Creates admitted since the census: each takes an address the census did not see. */
  private readonly admitted = new Set<string>();

  record(census: AddressCensus): void {
    const room = roomOf(census);
    if (room === null) return;
    this.room = room;
    this.admitted.clear();
  }

  /** Counts an admitted create against the free addresses until the next census. */
  took(holder: string): void { this.admitted.add(holder); }

  /** A refusal when `internal` may not take what is left; null to go on to the queue. */
  check(holder: string, internal: boolean, ratio: number, now: number): ReserveRefusal | null {
    const room = this.room;
    if (!internal || !(ratio > 0) || room === null || now - room.atMs > STALE_AFTER_MS || this.admitted.has(holder)) return null;
    const reserve = Math.ceil(room.capacity * Math.min(ratio, 0.9));
    const free = room.free - this.admitted.size;
    if (free > reserve) return null;
    return { retryAfterMs: Math.max(60_000, room.atMs + CENSUS_EVERY_MS - now), free, reserve };
  }
}

/** CUSTOMER_ADDRESS_RESERVE: a share 0..0.9 of the default network; unset is the default, "0" turns it off, a typo keeps the default. */
export const parseAddressReserve = (value: string | undefined): number => {
  const raw = value?.trim();
  if (raw === undefined || raw.length === 0 || !/^(0|0?\.[0-9]{1,3})$/u.test(raw)) return DEFAULT_CUSTOMER_ADDRESS_RESERVE;
  return Math.min(0.9, Number(raw));
};
