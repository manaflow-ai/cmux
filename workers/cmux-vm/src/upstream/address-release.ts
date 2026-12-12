/**
 * Paused-VM address release (RFD 0250, gap 4; cmux-platform#2854): a mesh member VM paused longer than
 * `releaseAfterPausedMinutes` gives its private-network address back, and keeps its memory; a start or resume puts it
 * back on the network, at the same address, beside the provider's start (src/handlers/vms.ts reattachMeshAddress).
 *
 * Why: on 2026-11-28 a /24 on the provider (the Slack bot's) was 254/254 with 245 of them paused VMs, and nothing could
 * start for over 24 h. A paused VM holds its address until it is deleted; nothing gave one back. The provider applies
 * `PUT /v5/vms/{id}/networks` to a paused VM without losing memory ("a paused VM applies it on resume"), and an attach
 * may name the address to take (`AttachNetwork.ipv4`), so the VM comes back at the address its mesh member row records.
 *
 * Only a VM this sweep can put back is released: one of this environment's VMs (`cmux_env`, `cmux_id`, exact slug)
 * whose live mesh member row (`cmux_vm.mesh_members`) names the network the provider shows it on. The member row stays:
 * it is the record of where the VM belongs, and what start and resume re-attach from.
 *
 * Each pass also heals: a member VM the provider shows running (or starting) with no network is attached again. That
 * covers a VM woken some way other than start or resume (the provider wakes a paused VM for a request to it), so such a
 * VM is off its network for at most one cron pass.
 *
 * Off unless CMUX_VM_ADDRESS_RELEASE is set (parseAddressRelease): "reattach" turns on only the putting back (start,
 * resume and the heal), a whole number of minutes turns on the release too. Turning release off again is "reattach",
 * never unset, while released VMs remain.
 */
import { Effect, Schema } from "effect";
import { UpstreamError } from "./client.ts";
import { makeUpstreamHttp, type UpstreamHttp } from "./live-http.ts";
import type { UpstreamConfig } from "./live.ts";
import { orphanSlug } from "./orphan-sweep.ts";

/** The shortest pause before a release: a VM paused for less is likely to be resumed soon. */
export const MIN_RELEASE_AFTER_PAUSED_MINUTES = 5;

export type AddressReleaseMode =
  | { readonly reattach: false; readonly releaseAfterPausedMinutes: null }
  | { readonly reattach: true; readonly releaseAfterPausedMinutes: number | null };

/**
 * CMUX_VM_ADDRESS_RELEASE: unset, empty or "off" is off; "reattach" puts released VMs back but releases none; a whole
 * number of minutes, at least MIN_RELEASE_AFTER_PAUSED_MINUTES, also releases. Anything else is off.
 */
export const parseAddressRelease = (value: string | undefined): AddressReleaseMode => {
  const text = value?.trim() ?? "";
  if (text === "reattach") return { reattach: true, releaseAfterPausedMinutes: null };
  if (/^\d+$/u.test(text) && Number(text) >= MIN_RELEASE_AFTER_PAUSED_MINUTES) return { reattach: true, releaseAfterPausedMinutes: Number(text) };
  return { reattach: false, releaseAfterPausedMinutes: null };
};

const PAGE_SIZE = 50;
/** 2,000 VMs per pass; a larger account is finished by later passes (the report says the listing was cut short). */
const MAX_PAGES = 40;
const CMUX_VM_ID = /^vm_[0-9a-hjkmnp-tv-z]{26}$/u;
const AWAKE_STATES: ReadonlySet<string> = new Set(["running", "starting"]);

const Attachment = Schema.Struct({
  vpc: Schema.optional(Schema.NullOr(Schema.String)),
  vpcId: Schema.optional(Schema.NullOr(Schema.String)),
  ipv4: Schema.optional(Schema.NullOr(Schema.String)),
});
const ListedVm = Schema.Struct({
  id: Schema.String,
  slug: Schema.optional(Schema.NullOr(Schema.String)),
  state: Schema.String,
  createdAt: Schema.String,
  updatedAt: Schema.optional(Schema.NullOr(Schema.String)),
  lastNetworkActivity: Schema.optional(Schema.NullOr(Schema.String)),
  metadata: Schema.optional(Schema.NullOr(Schema.Record({ key: Schema.String, value: Schema.String }))),
  vpcs: Schema.optional(Schema.NullOr(Schema.Array(Attachment))),
  networks: Schema.optional(Schema.NullOr(Schema.Array(Attachment))),
});
type ListedVm = Schema.Schema.Type<typeof ListedVm>;
const ListPage = Schema.Struct({ vms: Schema.Array(ListedVm) });
const NetworksAnswer = Schema.Struct({
  vpcs: Schema.optional(Schema.NullOr(Schema.Array(Attachment))),
  networks: Schema.optional(Schema.NullOr(Schema.Array(Attachment))),
});

/** Where a VM belongs, from its live mesh member row: the mesh's provider network id and the recorded address. */
export interface MemberNetwork {
  readonly tenantId: string;
  readonly network: string;
  readonly ipv4: string | null;
}

/** The provider networks a VM answer shows it on, or null when the answer is ambiguous (never acted on). */
export const attachmentsOf = (vm: { readonly vpcs?: ReadonlyArray<typeof Attachment.Type> | null | undefined; readonly networks?: ReadonlyArray<typeof Attachment.Type> | null | undefined }) => {
  const vpcs = vm.vpcs ?? undefined, networks = vm.networks ?? undefined;
  if (vpcs !== undefined && networks !== undefined && JSON.stringify(vpcs) !== JSON.stringify(networks)) return null;
  const entries = vpcs ?? networks;
  if (entries === undefined) return null;
  const out: Array<{ readonly network: string; readonly ipv4: string | null }> = [];
  for (const entry of entries) {
    const network = entry.vpc ?? entry.vpcId ?? null;
    if (network === null || (entry.vpcId != null && entry.vpcId !== network)) return null;
    out.push({ network, ipv4: entry.ipv4 ?? null });
  }
  return out;
};

export interface ReleasedVm {
  readonly upstreamId: string;
  readonly cmuxId: string;
  readonly tenant: string;
  readonly network: string;
  readonly ipv4: string | null;
  /** When the VM last did anything (latest of created, updated and last network activity). */
  readonly pausedSince: string;
}

export interface AddressReleaseReport {
  /** VMs of this environment the provider listed. */
  readonly listed: number;
  /** False when the page cap stopped the listing; the rest is handled by a later pass. */
  readonly complete: boolean;
  /** Paused member VMs past the threshold still holding their address: released this pass (or, dry run, would be). */
  readonly candidates: ReadonlyArray<ReleasedVm>;
  /** Provider ids whose address was released. */
  readonly released: ReadonlyArray<string>;
  /** Provider ids a re-read found changed (woken, moved, gone): kept. */
  readonly kept: ReadonlyArray<string>;
  /** Provider ids running with no network that were put back on it. */
  readonly healed: ReadonlyArray<string>;
  /** Provider ids whose re-read, release or heal failed; the next pass tries again. */
  readonly failed: ReadonlyArray<string>;
}

export interface AddressReleaseOptions<E = unknown, R = never> {
  readonly nowMs: number;
  readonly mode: AddressReleaseMode;
  /** The live mesh member row of each cmux VM id that has one (tenant, network, address); the others are absent. */
  readonly members: (cmuxIds: ReadonlyArray<string>) => Effect.Effect<ReadonlyMap<string, MemberNetwork>, E, R>;
  /**
   * Runs before each release, which is skipped (failed) when it fails: clears the member row's network_held
   * (db/address-release.ts clearNetworkHeld), so the VM's next start reads the provider and re-attaches it
   * (handlers/vms.ts reattachMeshAddress). Absent: nothing runs.
   */
  readonly beforeRelease?: (vm: ReleasedVm) => Effect.Effect<void, E, R>;
  /** List and report only. */
  readonly dryRun: boolean;
  /** Releases plus heals per pass (default 100): each is a re-read and a PUT, inside the cron's subrequest budget. */
  readonly maxActions?: number;
}

const ownedId = (environment: string, vm: ListedVm): string | null => {
  const metadata = vm.metadata ?? {};
  if (metadata["cmux_env"] !== environment) return null;
  const cmuxId = metadata["cmux_id"];
  if (cmuxId === undefined || !CMUX_VM_ID.test(cmuxId) || vm.slug !== orphanSlug(environment, cmuxId)) return null;
  return cmuxId;
};

/** The latest of created, updated and last network activity in epoch ms; null when any is unreadable (never old). */
const lastUsedMs = (vm: ListedVm): number | null => {
  const created = Date.parse(vm.createdAt);
  if (!Number.isFinite(created)) return null;
  let last = created;
  for (const at of [vm.updatedAt, vm.lastNetworkActivity]) {
    if (at === undefined || at === null) continue;
    const ms = Date.parse(at);
    if (!Number.isFinite(ms)) return null;
    last = Math.max(last, ms);
  }
  return last;
};

/** A paused member VM past the threshold, on exactly its member network: one to release. */
const releasable = (environment: string, vm: ListedVm, member: MemberNetwork | undefined, nowMs: number, afterMs: number): ReleasedVm | null => {
  const cmuxId = ownedId(environment, vm);
  if (cmuxId === null || member === undefined || vm.state !== "paused") return null;
  const last = lastUsedMs(vm);
  if (last === null || nowMs - last < afterMs) return null;
  const attached = attachmentsOf(vm);
  if (attached === null || attached.length !== 1 || attached[0]!.network !== member.network) return null;
  return { upstreamId: vm.id, cmuxId, tenant: member.tenantId, network: member.network, ipv4: attached[0]!.ipv4 ?? member.ipv4, pausedSince: new Date(last).toISOString() };
};

/** A member VM awake with no network: one to put back. */
const healable = (environment: string, vm: ListedVm, member: MemberNetwork | undefined): boolean => {
  if (ownedId(environment, vm) === null || member === undefined || !AWAKE_STATES.has(vm.state)) return false;
  const attached = attachmentsOf(vm);
  return attached !== null && attached.length === 0;
};

/**
 * Puts a VM on `network`, at `ipv4` when given; that address taken meanwhile (409) attaches at a fresh one. Returns the
 * address the provider gave.
 */
export const attachAt = (http: UpstreamHttp, operation: string, upstreamId: string, network: string, ipv4: string | null) => {
  const put = (address: string | null) =>
    http.json(operation, "PUT", `/v5/vms/${encodeURIComponent(upstreamId)}/networks`, { networks: [{ vpc: network, ...(address === null ? {} : { ipv4: address }) }] });
  return put(ipv4).pipe(
    Effect.catchIf((error) => ipv4 !== null && error.status === 409, () => put(null)),
    Effect.flatMap((body) => Schema.decodeUnknown(NetworksAnswer)(body).pipe(Effect.mapError(() => new UpstreamError({ operation, status: null })))),
    Effect.flatMap((body) => {
      const attached = attachmentsOf(body);
      const entry = attached?.find((x) => x.network === network);
      return entry === undefined ? Effect.fail(new UpstreamError({ operation, status: null })) : Effect.succeed({ ipv4: entry.ipv4 });
    }),
  );
};

export const releasePausedAddresses = <E, R>(config: UpstreamConfig, options: AddressReleaseOptions<E, R>) =>
  Effect.gen(function* () {
    const empty: AddressReleaseReport = { listed: 0, complete: true, candidates: [], released: [], kept: [], healed: [], failed: [] };
    if (!options.mode.reattach) return empty;
    const http = makeUpstreamHttp(config);
    const environment = config.environment;
    const listedVms: ListedVm[] = [];
    let complete = false;
    for (let page = 0; page < MAX_PAGES; page += 1) {
      const query = new URLSearchParams({ metadata: `cmux_env:${environment}`, limit: String(PAGE_SIZE), offset: String(page * PAGE_SIZE) });
      const body = yield* http.json("listAddressHolders", "GET", `/v5/vms?${query.toString()}`).pipe(
        Effect.flatMap(Schema.decodeUnknown(ListPage)),
        Effect.mapError((error) => (error instanceof UpstreamError ? error : new UpstreamError({ operation: "listAddressHolders", status: null }))),
      );
      // The filter is the provider's; ownedId checks it again and never trusts it alone.
      for (const vm of body.vms) if ((vm.metadata ?? {})["cmux_env"] === environment) listedVms.push(vm);
      if (body.vms.length < PAGE_SIZE) {
        complete = true;
        break;
      }
    }
    const ids = [...new Set(listedVms.map((vm) => ownedId(environment, vm)).filter((id): id is string => id !== null))];
    const members = yield* options.members(ids).pipe(Effect.mapError(() => new UpstreamError({ operation: "addressRelease.members", status: null })));
    const memberOf = (vm: ListedVm) => {
      const id = ownedId(environment, vm);
      return id === null ? undefined : members.get(id);
    };
    const after = options.mode.releaseAfterPausedMinutes;
    const candidates = after === null
      ? []
      : listedVms.map((vm) => releasable(environment, vm, memberOf(vm), options.nowMs, after * 60_000)).filter((vm): vm is ReleasedVm => vm !== null);
    const heals = listedVms.filter((vm) => healable(environment, vm, memberOf(vm)));
    const released: string[] = [], kept: string[] = [], healed: string[] = [], failed: string[] = [];
    if (!options.dryRun) {
      let budget = options.maxActions ?? 100;
      // Heals first: a VM awake without its network is broken now; a release only frees room.
      for (const vm of heals) {
        if (budget <= 0) break;
        budget -= 1;
        const member = memberOf(vm)!;
        const now = yield* Effect.either(http.json("readHealCandidate", "GET", `/v5/vms/${encodeURIComponent(vm.id)}`).pipe(Effect.flatMap(Schema.decodeUnknown(ListedVm))));
        if (now._tag === "Left") {
          failed.push(vm.id);
          continue;
        }
        if (!healable(environment, now.right, member) || ownedId(environment, now.right) !== ownedId(environment, vm)) {
          kept.push(vm.id);
          continue;
        }
        const outcome = yield* Effect.either(attachAt(http, "healVmAddress", vm.id, member.network, member.ipv4));
        (outcome._tag === "Right" ? healed : failed).push(vm.id);
      }
      for (const vm of candidates) {
        if (budget <= 0) break;
        budget -= 1;
        // Read again right before the release: a VM resumed or moved since the listing is kept.
        const now = yield* Effect.either(http.json("readReleaseCandidate", "GET", `/v5/vms/${encodeURIComponent(vm.upstreamId)}`).pipe(Effect.flatMap(Schema.decodeUnknown(ListedVm))));
        if (now._tag === "Left") {
          failed.push(vm.upstreamId);
          continue;
        }
        const still = releasable(environment, now.right, members.get(vm.cmuxId), options.nowMs, after! * 60_000);
        if (still === null || still.cmuxId !== vm.cmuxId) {
          kept.push(vm.upstreamId);
          continue;
        }
        if (options.beforeRelease !== undefined && (yield* Effect.either(options.beforeRelease(still)))._tag === "Left") {
          failed.push(vm.upstreamId);
          continue;
        }
        const outcome = yield* Effect.either(http.json("releaseVmAddress", "PUT", `/v5/vms/${encodeURIComponent(vm.upstreamId)}/networks`, { networks: [] }));
        (outcome._tag === "Right" ? released : failed).push(vm.upstreamId);
      }
    }
    const report: AddressReleaseReport = { listed: listedVms.length, complete, candidates, released, kept, healed, failed };
    return report;
  });
