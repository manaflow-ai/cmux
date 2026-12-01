/**
 * Address census (lane cloud-control-plane-users, gap 1): how many provider network addresses this environment's
 * account holds, whose they are, and how close each network is to full.
 *
 * Every product machine goes through this Worker with one provider key per environment, so the whole environment is
 * one provider team. A VM in a private network holds one of its addresses while it runs and while it is paused. On
 * 2026-11-28 a /24 private network on the provider (10.166.100.0/24, the Slack bot's) was 254/254 with 245 of them
 * paused VMs, and the bot could not start a machine for over 24 h. Nothing counted it: this does, every cron pass, for
 * every IPv4 private network the key can list (team meshes, which are /20s, and anyone else's on the account), and
 * raises `cmux_vm_address_alert` at ALERT_RATIO of any of them.
 *
 * Counts:
 *  - `account`: the provider's own per-state totals for the whole team (one `GET /v5/vms?limit=1`); trusted as is.
 *  - `owners`: every VM the listing returns, split by who it is for. `internal` is a VM whose `cmux_tenant` is one of
 *    ours (MANAFLOW_TEAM_TENANT_IDS) or that this environment did not make (no `cmux_env` of ours: agents, bots and
 *    anything else on the key); `customer` is every other tenant's. Only the states that hold an address count.
 *  - `networks`: each private network the listed VMs sit in, by id and slug, its usable addresses (2^(32-prefix) - 2) and
 *    its members in the listing (every state: a paused or stopped member keeps its address). Counted from the same
 *    `GET /v5/vms` pages as `owners`, not from `GET /v5/vpcs/{id}/ips` `totalCount`: production 2026-12-01 09:2xZ that
 *    read gave the company team's mesh (10.135.208.0/20) 6 addresses while the provider listed 355 members in it, and
 *    the 40-page VM and 8-page network caps cut the census at 2,000 of 3,597 VMs and 400 of 650 networks. A network
 *    other than a team mesh whose members all sit in one /24 is measured by that /24 (254): the provider fills such a
 *    VPC one /24 at a time and refused a /16 at 254 (2026-11-28). Only when `defaultNetworkAddresses` is set
 *    (PROVIDER_DEFAULT_NETWORK_ADDRESSES) is a `default` network added: the account's address-holding VMs less those
 *    reserved in a listed network. Unset, none is assumed: a VM outside every listed network is not known to hold a
 *    scarce address.
 *
 * A read that fails leaves its part null (never a guessed zero), so a dashboard or alert never reads a failed census as
 * an empty account.
 */
import { Effect, Schema } from "effect";
import { UpstreamError } from "./client.ts";
import { makeUpstreamHttp } from "./live-http.ts";
import type { UpstreamConfig } from "./live.ts";

/** A network at or over this share of its addresses raises `cmux_vm_address_alert`. */
export const ALERT_RATIO = 0.8;
/** States in which a VM keeps its network address. A stopped VM gives it back. */
export const ADDRESS_HOLDING_STATES: ReadonlySet<string> = new Set(["running", "starting", "paused", "pausing"]);
const PAGE_SIZE = 50;
/** 8,000 VMs per pass (the account held 3,597 on 2026-12-01); a larger listing reports `complete: false`. */
const MAX_PAGES = 160;
/** A team mesh's VPC slug: cmux-platform gives each its own /20, which the provider fills past its first /24. */
const MESH_PREFIX = "cmux-mesh-";

const Counts = Schema.Struct({
  totalCount: Schema.Number,
  runningCount: Schema.optional(Schema.Number),
  startingCount: Schema.optional(Schema.Number),
  pausedCount: Schema.optional(Schema.Number),
  pausingCount: Schema.optional(Schema.Number),
  stoppedCount: Schema.optional(Schema.Number),
});
const Membership = Schema.Struct({
  vpcId: Schema.optional(Schema.NullOr(Schema.String)),
  vpcSlug: Schema.optional(Schema.NullOr(Schema.String)),
  cidr: Schema.optional(Schema.NullOr(Schema.String)),
  ipv4: Schema.optional(Schema.NullOr(Schema.String)),
});
const ListedVm = Schema.Struct({
  id: Schema.String,
  state: Schema.String,
  metadata: Schema.optional(Schema.NullOr(Schema.Record({ key: Schema.String, value: Schema.String }))),
  networks: Schema.optional(Schema.NullOr(Schema.Array(Membership))),
});
const VmPage = Schema.Struct({ vms: Schema.Array(ListedVm) });

export interface AccountCounts {
  readonly total: number;
  readonly running: number;
  readonly starting: number;
  readonly paused: number;
  readonly pausing: number;
  readonly stopped: number;
  /** running + starting + paused + pausing: the VMs holding an address. */
  readonly holding: number;
}

export interface OwnerCounts {
  /** Address-holding VMs for our own tenants, or not made by this environment. */
  readonly internal: number;
  /** Address-holding VMs for every other tenant. */
  readonly customer: number;
  /** Of `internal` and `customer`, the paused ones (they hold an address and run nothing). */
  readonly internalPaused: number;
  readonly customerPaused: number;
  /** VMs listed; false `complete` means the page cap cut the listing short. */
  readonly listed: number;
  readonly complete: boolean;
}

export interface NetworkUse {
  /** The network id, or `default` for the team's default network. */
  readonly id: string;
  readonly slug: string | null;
  readonly cidr: string | null;
  readonly capacity: number;
  readonly held: number;
  readonly ratio: number;
}

export interface AddressCensus {
  readonly at: string;
  readonly account: AccountCounts | null;
  readonly owners: OwnerCounts | null;
  readonly networks: ReadonlyArray<NetworkUse> | null;
  /** False when the VM page cap cut the listing the networks are counted from short. */
  readonly networksComplete: boolean;
  /** Networks at or over ALERT_RATIO. */
  readonly alerts: ReadonlyArray<NetworkUse>;
}

export interface AddressCensusOptions {
  readonly nowMs: number;
  /** Stack team ids that are ours (MANAFLOW_TEAM_TENANT_IDS). */
  readonly internalTenants: ReadonlyArray<string>;
  /** Usable addresses on a default network every VM outside a listed network shares; unset: none is assumed. */
  readonly defaultNetworkAddresses?: number;
}

/** PROVIDER_DEFAULT_NETWORK_ADDRESSES: a whole number 1..65534; anything else is unset. */
export const parseDefaultNetworkAddresses = (value: string | undefined): number | undefined => {
  const raw = value?.trim();
  if (raw === undefined || !/^[0-9]{1,5}$/u.test(raw)) return undefined;
  const n = Number(raw);
  return n >= 1 && n <= 65_534 ? n : undefined;
};

/** Usable IPv4 addresses in a CIDR block (network and broadcast excluded), or null for anything unreadable. */
export const usableAddresses = (cidr: string): number | null => {
  const match = /^\d{1,3}(?:\.\d{1,3}){3}\/(\d{1,2})$/u.exec(cidr.trim());
  if (match === null) return null;
  const prefix = Number(match[1]);
  if (prefix < 8 || prefix > 30) return null;
  return 2 ** (32 - prefix) - 2;
};

const use = (id: string, slug: string | null, cidr: string | null, capacity: number, held: number): NetworkUse =>
  ({ id, slug, cidr, capacity, held, ratio: capacity > 0 ? Math.round((held / capacity) * 1000) / 1000 : 1 });

/** Who a listed VM is for: `internal` (ours or not made here) or `customer`. */
export const ownerOf = (metadata: Readonly<Record<string, string>>, environment: string, internal: ReadonlySet<string>): "internal" | "customer" => {
  if (metadata["cmux_env"] !== environment) return "internal";
  const tenant = metadata["cmux_tenant"];
  return tenant !== undefined && !internal.has(tenant) ? "customer" : "internal";
};

interface Members { readonly id: string; readonly slug: string | null; readonly cidr: string; count: number; readonly blocks: Map<string, number> }

/** One VM's membership in a private network, with the /24 its address sits in. */
const countMember = (members: Map<string, Members>, network: Schema.Schema.Type<typeof Membership>): void => {
  const ipv4 = network.ipv4 ?? null, cidr = network.cidr ?? null;
  if (ipv4 === null || cidr === null || !/^\d{1,3}(?:\.\d{1,3}){3}$/u.test(ipv4)) return;
  const id = network.vpcId ?? network.vpcSlug ?? cidr;
  const entry = members.get(id) ?? { id, slug: network.vpcSlug ?? null, cidr, count: 0, blocks: new Map<string, number>() };
  entry.count += 1;
  const block = `${ipv4.split(".").slice(0, 3).join(".")}.0/24`;
  entry.blocks.set(block, (entry.blocks.get(block) ?? 0) + 1);
  members.set(id, entry);
};

/** A network's use: its whole range, or (not a team mesh) its busiest /24 when that /24 is the fuller of the two. */
export const networkUse = (entry: Members): NetworkUse | null => {
  const capacity = usableAddresses(entry.cidr);
  if (capacity === null) return null;
  const [block, held] = [...entry.blocks.entries()].reduce((a, b) => (b[1] > a[1] ? b : a), ["", 0] as [string, number]);
  if (capacity > 254 && !(entry.slug ?? "").startsWith(MESH_PREFIX) && held / 254 > entry.count / capacity) {
    return use(entry.id, entry.slug, block, 254, held);
  }
  return use(entry.id, entry.slug, entry.cidr, capacity, entry.count);
};

const orNull = <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.orElseSucceed(() => null));

export const addressCensus = (config: UpstreamConfig, options: AddressCensusOptions) =>
  Effect.gen(function* () {
    const http = makeUpstreamHttp(config);
    const get = <A, I>(operation: string, path: string, schema: Schema.Schema<A, I>) =>
      http.json(operation, "GET", path).pipe(
        Effect.flatMap(Schema.decodeUnknown(schema)),
        Effect.mapError((error) => (error instanceof UpstreamError ? error : new UpstreamError({ operation, status: null }))),
      );

    const account = yield* orNull(get("censusAccount", "/v5/vms?limit=1", Counts).pipe(Effect.map((body): AccountCounts => {
      const running = body.runningCount ?? 0, starting = body.startingCount ?? 0, paused = body.pausedCount ?? 0;
      const pausing = body.pausingCount ?? 0, stopped = body.stoppedCount ?? 0;
      return { total: body.totalCount, running, starting, paused, pausing, stopped, holding: running + starting + paused + pausing };
    })));

    const internal: ReadonlySet<string> = new Set(options.internalTenants);
    const members = new Map<string, Members>();
    const owners = yield* orNull(Effect.gen(function* () {
      let listed = 0, complete = false;
      const counts = { internal: 0, customer: 0, internalPaused: 0, customerPaused: 0 };
      for (let page = 0; page < MAX_PAGES; page += 1) {
        const query = new URLSearchParams({ limit: String(PAGE_SIZE), offset: String(page * PAGE_SIZE) });
        const body = yield* get("censusList", `/v5/vms?${query.toString()}`, VmPage);
        for (const vm of body.vms) {
          listed += 1;
          for (const network of vm.networks ?? []) countMember(members, network);
          if (!ADDRESS_HOLDING_STATES.has(vm.state)) continue;
          const owner = ownerOf(vm.metadata ?? {}, config.environment, internal);
          counts[owner] += 1;
          if (vm.state === "paused") counts[owner === "internal" ? "internalPaused" : "customerPaused"] += 1;
        }
        if (body.vms.length < PAGE_SIZE) {
          complete = true;
          break;
        }
      }
      const result: OwnerCounts = { ...counts, listed, complete };
      return result;
    }));

    const networksComplete = owners?.complete ?? false;
    const listedNetworks = owners === null ? null : [...members.values()].map(networkUse).filter((x): x is NetworkUse => x !== null);
    // A configured default network holds every address-holding VM not reserved in a listed network. Without the network
    // list it is counted as holding them all: an over-count raises an alert early, an under-count would miss it full.
    const inNetworks = (listedNetworks ?? []).reduce((sum, network) => sum + network.held, 0);
    const defaultNetwork = account === null || options.defaultNetworkAddresses === undefined ? [] :
      [use("default", null, null, options.defaultNetworkAddresses, Math.max(0, account.holding - inNetworks))];
    const networks = listedNetworks === null && defaultNetwork.length === 0 ? null : [...defaultNetwork, ...(listedNetworks ?? [])];

    const census: AddressCensus = {
      at: new Date(options.nowMs).toISOString(),
      account,
      owners,
      networks,
      networksComplete,
      alerts: (networks ?? []).filter((network) => network.ratio >= ALERT_RATIO),
    };
    return census;
  });

/** The census as one log line, plus one alert line per network at or over ALERT_RATIO. */
export const censusLogLines = (census: AddressCensus, environment: string): ReadonlyArray<{ readonly level: "log" | "error"; readonly line: string }> => [
  { level: "log", line: JSON.stringify({ event: "cmux_vm_address_census", environment, ...census, alerts: census.alerts.length }) },
  ...census.alerts.map((network) => ({
    level: "error" as const,
    line: JSON.stringify({
      event: "cmux_vm_address_alert", environment, network: network.id, slug: network.slug, cidr: network.cidr, held: network.held,
      capacity: network.capacity, ratio: network.ratio, threshold: ALERT_RATIO,
      internal: census.owners?.internal ?? null, customer: census.owners?.customer ?? null,
      internal_paused: census.owners?.internalPaused ?? null, customer_paused: census.owners?.customerPaused ?? null,
    }),
  })),
];
