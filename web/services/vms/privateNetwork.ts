import { createHash, randomUUID } from "node:crypto";
import * as Effect from "effect/Effect";
import * as Fiber from "effect/Fiber";
import type { ProviderId } from "./drivers";
import { trace } from "@opentelemetry/api";
import { setSpanAttributes } from "../telemetry";
import { vmNetworkNamespace, vmNetworkSlugPrefix, vmPrivateNetworkEnabled, type VmRuntimeEnv } from "./config";
import {
  VmAccessGrantRevokedError,
  VmAccessGrantMutationBusyError,
  VmPrivateNetworkUnavailableError,
  VmTunnelNotFoundError,
  type VmDatabaseError,
} from "./errors";
import { VmProviderGateway, type VmProviderGatewayShape } from "./providerGateway";
import {
  VmRepository,
  type CloudVmNetworkRow,
  type CloudVmTunnelRow,
  type VmRepositoryShape,
} from "./repository";
import { listTeamMemberIdsWithTimeout, type VmTeamDirectory } from "./teamDirectory";
import { isProviderTunnelNetworkOverlap } from "./providerErrors";
import type { ProviderNetwork, ProviderTunnel, ProviderCredential } from "./drivers";

/**
 * Private networking: one provider network per cmux account, and one WireGuard
 * tunnel per computer the account signs in from.
 *
 * The shape of the feature is "the user's machines and the user's computers are
 * on one network, and nothing else is". Machines join at create; computers join
 * by enrolling a tunnel here. Because the machines then need no public inbound
 * port, an account with no tunnel up cannot reach its own machines — which is
 * the point, and is why every client is expected to bring a tunnel up before
 * attaching rather than treating it as an optional extra.
 *
 * The private half of a tunnel's keypair is generated on the user's computer
 * and never sent here, so nothing this module stores or returns can be used to
 * impersonate a device.
 */

/** A tunnel's client-facing state: everything needed to bring a WireGuard interface up. */
export type VmTunnelDescriptor = {
  readonly accessGrantId: string;
  readonly tunnelId: string;
  readonly provider: ProviderId;
  readonly deviceFingerprint: string;
  readonly tunnelPurpose: "terminal" | "browser";
  readonly deviceName: string | null;
  /**
   * WireGuard configuration text with a blank `PrivateKey` line. The client
   * fills that line in from its own keystore; the server has never seen the
   * key and cannot reconstruct it.
   */
  readonly clientConfig: string;
  readonly clientPublicKey: string;
  readonly serverPublicKey: string;
  readonly endpointHost: string | null;
  readonly endpointPort: number;
  /** The ranges the client routes through the tunnel (its `AllowedIPs`). */
  readonly routes: readonly string[];
  /** The tunnel's address inside the network — what the account's machines see it as. */
  readonly addressV4: string | null;
  readonly addressV6: string | null;
  readonly network: {
    readonly id: string;
    readonly cidr: string | null;
    readonly cidrV6: string | null;
  };
  readonly networks: ReadonlyArray<{
    readonly id: string;
    readonly cidr: string | null;
    readonly cidrV6: string | null;
    readonly scope: "user" | "team";
  }>;
  /** True when this call created the tunnel rather than reading an existing one. */
  readonly created: boolean;
  /** True when the client's key did not match the record and the tunnel's keys were replaced. */
  readonly rotated: boolean;
};

/**
 * A WireGuard public key as the client sends it: 32 bytes, standard base64,
 * so exactly 44 characters ending in `=`.
 *
 * Validated here rather than at the provider so a typo is a 400 from cmux with
 * a usable message, not an opaque provider rejection halfway through enrolling.
 */
export function isWireGuardPublicKey(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const trimmed = value.trim();
  // The final Base64 sextet may be a digit. For a 32-byte value it is one of
  // the 16 characters whose low four bits are zero, including 0, 4, and 8.
  // Decode and re-encode as the canonical check instead of duplicating that
  // alphabet subset in a fragile regular expression.
  if (!/^[A-Za-z0-9+/]{43}=$/.test(trimmed)) return false;
  const decoded = Buffer.from(trimmed, "base64");
  return decoded.length === 32 && decoded.toString("base64") === trimmed;
}

export { vmNetworkNamespace };

function namespacedPrefix(kind: "net" | "team-net" | "wg", env: VmRuntimeEnv): string {
  return vmNetworkSlugPrefix(kind, vmNetworkNamespace(env));
}

/**
 * The provider-side slug for an account's network.
 *
 * Hashed rather than derived from the user id directly: cmux's provider account
 * is shared by every cmux user, so slugs are visible to whoever reads that
 * account's resource list, and a raw Stack Auth user id there would be an
 * avoidable identifier leak. The hash is stable, so the same account always
 * resolves to the same network without a lookup. See {@link vmNetworkNamespace}
 * for the deployment prefix.
 */
export function networkSlugForUser(userId: string, env: VmRuntimeEnv = process.env): string {
  return `${namespacedPrefix("net", env)}-${accountHash("network", userId)}`;
}

/**
 * The pool production user networks take their IPv4 range from, and the size
 * of each range.
 *
 * Freestyle derives a /24 (254 members) when a network is created without a
 * CIDR, and a network's CIDR is fixed for its life. Every machine and every
 * Mac tunnel attachment holds one address, so a /24 filled up and refused new
 * machines. A /20 holds 4,094, 16 times more than the busiest network has ever
 * used, and keeps 1,024 slots in the pool, so the chance that a user's range
 * overlaps a team network is small even once the platform's band reaches
 * this pool. The pool sits inside 10.0.0.0/8, which every
 * tunnel routes by default, and above the band the platform derives its /24s
 * from (10.16-10.97 so far), so a user's own range does not overlap the
 * platform-derived team networks their tunnel also attaches. Different users
 * may share a range: provider address reservations are scoped to one network,
 * and a tunnel attaches only its owner's network plus team networks.
 */
const USER_NETWORK_POOL_BASE = (10 << 24) + (192 << 16);
const USER_NETWORK_POOL_SLOTS = 1024;
const USER_NETWORK_RANGE_SIZE = 4096;

/** The IPv4 /20 a production user's network is created with. */
export function userNetworkCidr(userId: string): string {
  const slot = Number.parseInt(accountHash("network-cidr", userId).slice(0, 8), 16) % USER_NETWORK_POOL_SLOTS;
  const base = USER_NETWORK_POOL_BASE + slot * USER_NETWORK_RANGE_SIZE;
  return `${[24, 16, 8, 0].map((shift) => (base >>> shift) & 255).join(".")}/20`;
}

/**
 * Production team networks use a separate /20 pool from user networks. The
 * candidate order is deterministic per team, but every slot is probed so two
 * teams that hash to the same preferred slot still receive distinct ranges.
 */
const TEAM_NETWORK_POOL_BASE = (10 << 24) + (128 << 16);
const TEAM_NETWORK_POOL_SLOTS = 1024;

/** Every production /20 candidate, starting at the team's preferred slot. */
export function teamNetworkCidrCandidates(teamId: string): string[] {
  const preferredSlot = Number.parseInt(accountHash("team-network-cidr", teamId).slice(0, 8), 16) % TEAM_NETWORK_POOL_SLOTS;
  return Array.from({ length: TEAM_NETWORK_POOL_SLOTS }, (_, offset) => {
    const base = TEAM_NETWORK_POOL_BASE + ((preferredSlot + offset) % TEAM_NETWORK_POOL_SLOTS) * USER_NETWORK_RANGE_SIZE;
    return `${[24, 16, 8, 0].map((shift) => (base >>> shift) & 255).join(".")}/20`;
  });
}

/** The deterministic first-choice production /20 for a team. */
export function teamNetworkCidr(teamId: string): string {
  return teamNetworkCidrCandidates(teamId)[0]!;
}

/**
 * The provider-side slug for a team's network. Hashed for the same reason as
 * the account slug. Because it is derived from the team id, the provider's
 * network list remains the record of team network objects: finding one is a
 * read by this slug, while the control plane separately reserves production
 * CIDRs before creating a new object.
 */
export function networkSlugForTeam(teamId: string, env: VmRuntimeEnv = process.env): string {
  return `${namespacedPrefix("team-net", env)}-${accountHash("team-network", teamId)}`;
}

/** The provider-side slug for one of an account's computers. Same reasoning as the network slug. */
export function tunnelSlugForDevice(
  userId: string,
  deviceFingerprint: string,
  tunnelPurpose: "terminal" | "browser" = "browser",
  env: VmRuntimeEnv = process.env,
): string {
  return `${namespacedPrefix("wg", env)}-${accountHash("tunnel", `${userId}\0${deviceFingerprint}\0${tunnelPurpose}`)}`;
}

function accountHash(domain: string, value: string): string {
  return createHash("sha256").update(`cmux:${domain}:`).update(value).digest("hex").slice(0, 32);
}

/**
 * Why private networking is unavailable for `provider`, or null when it works.
 *
 * Both reasons are deployment-level rather than per-request: the provider does
 * not implement it, or an operator turned it off. Neither is retryable, so
 * callers surface it and stop instead of backing off.
 */
export function privateNetworkUnavailableReason(
  provider: ProviderId,
  supportsPrivateNetworking: boolean,
  env: VmRuntimeEnv = process.env,
): string | null {
  if (!vmPrivateNetworkEnabled(env)) {
    return "Cloud VM private networking is disabled for this environment";
  }
  if (!supportsPrivateNetworking) {
    return `${provider} does not serve private networks`;
  }
  return null;
}

type PrivateNetworkGateway = {
  readonly ensureNetwork: NonNullable<VmProviderGatewayShape["ensureNetwork"]>;
  readonly getNetwork?: NonNullable<VmProviderGatewayShape["getNetwork"]>;
};

type PrivateNetworkingGateway = PrivateNetworkGateway & {
  readonly createTunnel: NonNullable<VmProviderGatewayShape["createTunnel"]>;
  readonly getTunnel: NonNullable<VmProviderGatewayShape["getTunnel"]>;
  readonly rotateTunnelKey: NonNullable<VmProviderGatewayShape["rotateTunnelKey"]>;
  readonly deleteTunnel: NonNullable<VmProviderGatewayShape["deleteTunnel"]>;
  readonly attachTunnelNetwork?: NonNullable<VmProviderGatewayShape["attachTunnelNetwork"]>;
  readonly detachTunnelNetwork?: NonNullable<VmProviderGatewayShape["detachTunnelNetwork"]>;
};

type PrivateNetworkRepo = {
  readonly findNetwork: NonNullable<VmRepositoryShape["findNetwork"]>;
  readonly upsertNetwork: NonNullable<VmRepositoryShape["upsertNetwork"]>;
  readonly claimTeamNetworkCidr?: NonNullable<VmRepositoryShape["claimTeamNetworkCidr"]>;
};

type PrivateNetworkingRepo = PrivateNetworkRepo & {
  readonly findTunnel: NonNullable<VmRepositoryShape["findTunnel"]>;
  readonly listUserTunnels: NonNullable<VmRepositoryShape["listUserTunnels"]>;
  readonly insertTunnel: NonNullable<VmRepositoryShape["insertTunnel"]>;
  readonly updateTunnel: NonNullable<VmRepositoryShape["updateTunnel"]>;
  readonly revokeTunnel: NonNullable<VmRepositoryShape["revokeTunnel"]>;
};

type PrivateAccessRepo = PrivateNetworkingRepo & {
  readonly findAccessGrant: NonNullable<VmRepositoryShape["findAccessGrant"]>;
  readonly findBlockingRevokedAccessGrant: NonNullable<VmRepositoryShape["findBlockingRevokedAccessGrant"]>;
  readonly listUserAccessGrants: NonNullable<VmRepositoryShape["listUserAccessGrants"]>;
  readonly upsertAccessGrant: NonNullable<VmRepositoryShape["upsertAccessGrant"]>;
  readonly upsertAccessGrantSession: NonNullable<VmRepositoryShape["upsertAccessGrantSession"]>;
  readonly listAccessGrantSessionIds: NonNullable<VmRepositoryShape["listAccessGrantSessionIds"]>;
  readonly renameAccessGrant: NonNullable<VmRepositoryShape["renameAccessGrant"]>;
  readonly listAccessGrantTunnels: NonNullable<VmRepositoryShape["listAccessGrantTunnels"]>;
  readonly claimAccessGrantMutation: NonNullable<VmRepositoryShape["claimAccessGrantMutation"]>;
  readonly releaseAccessGrantMutation: NonNullable<VmRepositoryShape["releaseAccessGrantMutation"]>;
  readonly revokeAccessGrant: NonNullable<VmRepositoryShape["revokeAccessGrant"]>;
};

/**
 * The gateway/repo members this module needs, or null when the running
 * composition lacks any of them. The members are declared optional only so
 * older test doubles compile; the live layers always provide them, so a null
 * here means "this composition has no private networking", not an error.
 */
function privateNetworkGateway(gateway: VmProviderGatewayShape, provider: ProviderId): PrivateNetworkGateway | null {
  const supportsProvisioning = gateway.supportsNetworkProvisioning ?? gateway.supportsPrivateNetworking;
  if (!supportsProvisioning?.(provider)) return null;
  const { ensureNetwork, getNetwork } = gateway;
  if (!ensureNetwork) return null;
  return { ensureNetwork, getNetwork };
}

function privateNetworkingGateway(gateway: VmProviderGatewayShape, provider: ProviderId): PrivateNetworkingGateway | null {
  if (!gateway.supportsPrivateNetworking?.(provider)) return null;
  const network = privateNetworkGateway(gateway, provider);
  const { createTunnel, getTunnel, rotateTunnelKey, deleteTunnel } = gateway;
  if (!network || !createTunnel || !getTunnel || !rotateTunnelKey || !deleteTunnel) return null;
  const { ensureNetwork, getNetwork } = network;
  return { ensureNetwork, getNetwork, createTunnel, getTunnel, rotateTunnelKey, deleteTunnel, attachTunnelNetwork: gateway.attachTunnelNetwork, detachTunnelNetwork: gateway.detachTunnelNetwork };
}

function privateNetworkRepo(repo: VmRepositoryShape): PrivateNetworkRepo | null {
  const { findNetwork, upsertNetwork, claimTeamNetworkCidr } = repo;
  if (!findNetwork || !upsertNetwork) return null;
  return { findNetwork, upsertNetwork, claimTeamNetworkCidr };
}

function privateNetworkingRepo(repo: VmRepositoryShape): PrivateNetworkingRepo | null {
  const network = privateNetworkRepo(repo);
  const { findTunnel, listUserTunnels, insertTunnel, updateTunnel, revokeTunnel } = repo;
  if (!network || !findTunnel || !listUserTunnels || !insertTunnel || !updateTunnel || !revokeTunnel) return null;
  const { findNetwork, upsertNetwork, claimTeamNetworkCidr } = network;
  return { findNetwork, upsertNetwork, claimTeamNetworkCidr, findTunnel, listUserTunnels, insertTunnel, updateTunnel, revokeTunnel };
}

function privateAccessRepo(repo: VmRepositoryShape): PrivateAccessRepo | null {
  const networking = privateNetworkingRepo(repo);
  const {
    findAccessGrant,
    findBlockingRevokedAccessGrant,
    listUserAccessGrants,
    upsertAccessGrant,
    upsertAccessGrantSession,
    listAccessGrantSessionIds,
    renameAccessGrant,
    listAccessGrantTunnels,
    claimAccessGrantMutation,
    releaseAccessGrantMutation,
    revokeAccessGrant,
  } = repo;
  if (
    !networking || !findAccessGrant || !findBlockingRevokedAccessGrant
    || !listUserAccessGrants || !upsertAccessGrant || !upsertAccessGrantSession
    || !listAccessGrantSessionIds || !renameAccessGrant
    || !listAccessGrantTunnels || !claimAccessGrantMutation
    || !releaseAccessGrantMutation || !revokeAccessGrant
  ) return null;
  return {
    ...networking,
    findAccessGrant,
    findBlockingRevokedAccessGrant,
    listUserAccessGrants,
    upsertAccessGrant,
    upsertAccessGrantSession,
    listAccessGrantSessionIds,
    renameAccessGrant,
    listAccessGrantTunnels,
    claimAccessGrantMutation,
    releaseAccessGrantMutation,
    revokeAccessGrant,
  };
}

// One mutation can read and then rotate or replace a peer. Each Freestyle API
// call has a 60-second deadline, so the fence must cover two serial calls plus
// database work. A crashed request becomes retryable after this bound.
const ACCESS_GRANT_MUTATION_LEASE_MS = 3 * 60_000;

/**
 * Serializes provider peer mutations for one physical Mac across serverless
 * instances. A crashed request releases the fence by expiry; a successful
 * request releases it immediately. We return busy instead of doing an
 * unfenced provider call.
 */
function withAccessGrantMutationLease<A, E, R>(
  repo: PrivateAccessRepo,
  accessGrantId: string,
  operation: Effect.Effect<A, E, R>,
) {
  return Effect.gen(function* () {
    const leaseId = randomUUID();
    const now = new Date();
    const claimed = yield* repo.claimAccessGrantMutation({
      id: accessGrantId,
      leaseId,
      now,
      leaseExpiresAt: new Date(now.getTime() + ACCESS_GRANT_MUTATION_LEASE_MS),
    });
    if (!claimed) {
      return yield* Effect.fail(new VmAccessGrantMutationBusyError({ accessGrantId }));
    }
    return yield* operation.pipe(Effect.ensuring(
      repo.releaseAccessGrantMutation({ id: accessGrantId, leaseId }).pipe(Effect.ignore),
    ));
  });
}

/** A team's network as the provider reports it. See {@link networkSlugForTeam}. */
export type TeamNetwork = {
  readonly providerNetworkId: string;
  readonly slug: string;
  readonly cidr: string | null;
  readonly cidrV6: string | null;
};

function teamNetworkFromProvider(network: ProviderNetwork, slug: string): TeamNetwork {
  return { providerNetworkId: network.id, slug: network.slug ?? slug, cidr: network.cidr, cidrV6: network.cidrV6 };
}

type TeamNetworkResolution = {
  readonly network: TeamNetwork | null;
  readonly fallbackReason: "no_capability" | "solo_team" | "not_member" | "directory_error" | "directory_timeout" | null;
};

function resolveTeamNetwork(input: {
  readonly userId: string;
  readonly billingTeamId?: string | null;
  readonly teamDirectory?: VmTeamDirectory;
  readonly directoryTimeoutMs?: number;
  readonly provider: ProviderId;
  readonly providerCredential?: ProviderCredential;
  readonly providerMetadata?: Record<string, unknown>;
  readonly providers: PrivateNetworkGateway;
  readonly repo: PrivateNetworkRepo;
}): Effect.Effect<TeamNetworkResolution, VmDatabaseError | import("./errors").VmProviderOperationError> {
  return Effect.gen(function* () {
    if (!input.billingTeamId || input.billingTeamId === input.userId) return { network: null, fallbackReason: "solo_team" as const };
    const getNetwork = input.providers.getNetwork;
    if (!input.teamDirectory || !getNetwork) return { network: null, fallbackReason: "no_capability" as const };
    const slug = networkSlugForTeam(input.billingTeamId);
    // The directory lookup and the provider read by slug are independent, so
    // every create pays the slower of the two instead of their sum (the two
    // were ~400ms and ~240ms in sequence). Membership still gates the result,
    // on reuse as well as on create, so a caller who left the team never lands
    // on its network. Only a current member joins the read, so only a member
    // sees its failure; every fallback interrupts it and returns at once.
    const existingRead = yield* Effect.fork(getNetwork(input.provider, slug));
    const fallBack = (fallbackReason: Exclude<TeamNetworkResolution["fallbackReason"], null>) =>
      Fiber.interruptFork(existingRead).pipe(Effect.as({ network: null, fallbackReason }));
    const result = yield* listTeamMemberIdsWithTimeout(input.teamDirectory, input.billingTeamId, input.directoryTimeoutMs);
    if ("error" in result) return yield* fallBack(result.error === "timeout" ? "directory_timeout" : "directory_error");
    if (result.memberIds === null) return yield* fallBack("directory_error");
    if (!result.memberIds.includes(input.userId)) return yield* fallBack("not_member");
    const existing = yield* Fiber.join(existingRead);
    if (existing) return { network: teamNetworkFromProvider(existing, slug), fallbackReason: null };
    if (result.memberIds.length <= 1) return { network: null, fallbackReason: "solo_team" as const };
    // No members-reach-each-other rule: each team VM admits the team network
    // itself, so tunnels reach team VMs but not each other's Macs.
    let cidr: string | undefined;
    if (vmNetworkNamespace() === null) {
      // A live production composition must reserve the range before asking
      // the provider to create the network. Older test compositions without
      // the claim method fall back to the personal network rather than
      // silently restoring the collision-prone hash-only allocator.
      const claimTeamNetworkCidr = input.repo.claimTeamNetworkCidr;
      if (!claimTeamNetworkCidr) return { network: null, fallbackReason: "no_capability" as const };
      cidr = yield* claimTeamNetworkCidr({
        teamId: input.billingTeamId,
        provider: input.provider,
        candidates: teamNetworkCidrCandidates(input.billingTeamId),
      });
    }
    const network = yield* input.providers.ensureNetwork(input.provider, {
      slug,
      displayName: slug,
      ...(cidr ? { cidr } : {}),
      membersRule: false,
      providerCredential: input.providerCredential,
      providerProject: providerProject(input.providerMetadata),
      providerRegion: providerRegion(input.providerMetadata),
    });
    return { network: teamNetworkFromProvider(network, slug), fallbackReason: null };
  });
}

/**
 * The network a new machine joins: the billing team's network when the client
 * routes team networks and the caller is a current member, otherwise the
 * account's own network, provisioned on first use.
 *
 * Fails closed when private networking is unavailable. Cloud machines must not
 * be created with public ingress as a degraded path.
 */
export function resolveOwnerNetwork(input: {
  readonly userId: string;
  readonly provider: ProviderId;
  readonly billingTeamId?: string | null;
  readonly teamDirectory?: VmTeamDirectory;
  readonly directoryTimeoutMs?: number;
  readonly providerCredential?: ProviderCredential;
  readonly providerMetadata?: Record<string, unknown>;
}): Effect.Effect<
  (CloudVmNetworkRow | TeamNetwork) & { readonly memberIngress: boolean; readonly scope: "user" | "team" },
  VmDatabaseError | VmPrivateNetworkUnavailableError | import("./errors").VmProviderOperationError,
  VmRepository | VmProviderGateway
> {
  return Effect.gen(function* () {
    const { providers, repo } = yield* requireOwnerNetworkComposition(input.provider);
    // The account's own row is read alongside the team lookup: a create that
    // falls back to the personal network would otherwise start this read only
    // after the directory and provider round trips finish.
    const [teamResolution, userRow] = yield* Effect.all(
      [resolveTeamNetwork({ ...input, providers, repo }), repo.findNetwork(input.userId, input.provider)],
      { concurrency: 2 },
    );
    const span = trace.getActiveSpan();
    if (span) setSpanAttributes(span, teamResolution.network
      ? { "cmux.vm.network.scope": "team", "cmux.vm.network.team_fallback": false }
      : { "cmux.vm.network.scope": "user", "cmux.vm.network.team_fallback": teamResolution.fallbackReason ?? "no_capability" });
    if (teamResolution.network) return { ...teamResolution.network, memberIngress: true, scope: "team" as const };
    const network = yield* resolveUserNetwork(input, providers, repo, userRow);
    return { ...network, memberIngress: false, scope: "user" as const };
  });
}

/** The account's own network, which every tunnel enrolls into as its home. */
export function requireOwnerNetwork(input: {
  readonly userId: string;
  readonly provider: ProviderId;
}): Effect.Effect<
  CloudVmNetworkRow,
  VmDatabaseError | VmPrivateNetworkUnavailableError | import("./errors").VmProviderOperationError,
  VmRepository | VmProviderGateway
> {
  return Effect.gen(function* () {
    const { providers, repo } = yield* requireOwnerNetworkComposition(input.provider);
    return yield* resolveUserNetwork(input, providers, repo);
  });
}

function requireOwnerNetworkComposition(provider: ProviderId) {
  return Effect.gen(function* () {
    const providers = privateNetworkGateway(yield* VmProviderGateway, provider);
    const repo = privateNetworkRepo(yield* VmRepository);
    const reason = privateNetworkUnavailableReason(provider, !!providers);
    if (!providers || !repo || reason) {
      return yield* Effect.fail(new VmPrivateNetworkUnavailableError({
        provider,
        reason: reason ?? "the VM repository composition has no private-network state",
      }));
    }
    return { providers, repo };
  });
}

function resolveUserNetwork(
  input: { readonly userId: string; readonly provider: ProviderId; readonly providerCredential?: ProviderCredential; readonly providerMetadata?: Record<string, unknown> },
  providers: PrivateNetworkGateway,
  repo: PrivateNetworkRepo,
  preloaded?: CloudVmNetworkRow | null,
) {
  return Effect.gen(function* () {
    const slug = networkSlugForUser(input.userId);
    const existing = preloaded !== undefined ? preloaded : yield* repo.findNetwork(input.userId, input.provider);
    // A namespaced deployment never reuses a network outside its namespace: a
    // dev database created before namespaces holds a row for the user's
    // production network. The upsert below replaces that row. Production
    // reuses its row whatever slug it stores.
    // A provider whose network lives in the user's own project (its calls
    // carry the user's credential) is revalidated on every resolve: the
    // project, region, VPC, firewall and NAT can change outside cmux, and only
    // a credentialed call can see or repair them.
    if (existing && (vmNetworkNamespace() === null || existing.slug === slug) && !input.providerCredential) return existing;

    // Production networks get a /20 (see userNetworkCidr). A namespaced
    // deployment keeps the platform's derived /24, which is unique within the
    // provider account: the /20 comes from the user id, so every dev stack
    // would give one person the same range, and a Mac running several builds
    // could not tell their machines' addresses apart. Existing networks keep
    // the range they were created with.
    const cidr = vmNetworkNamespace() === null ? userNetworkCidr(input.userId) : undefined;
    const network = yield* providers.ensureNetwork(input.provider, {
      slug,
      displayName: "cmux machines",
      ...(cidr ? { cidr } : {}),
      providerCredential: input.providerCredential,
      providerProject: providerProject(input.providerMetadata),
      providerRegion: providerRegion(input.providerMetadata),
    });
    // The provider call is idempotent by slug and the upsert is idempotent by
    // (user, provider), so two machines created at once converge on one row
    // and one network rather than racing to provision a second.
    return yield* repo.upsertNetwork({
      userId: input.userId,
      provider: input.provider,
      providerNetworkId: network.id,
      slug: network.slug ?? slug,
      cidr: network.cidr,
      cidrV6: network.cidrV6,
    });
  });
}

function providerProject(metadata: Record<string, unknown> | undefined): string | undefined {
  const value = metadata?.project ?? metadata?.gcpProject;
  return typeof value === "string" && value.trim() ? value.trim() : undefined;
}

function providerRegion(metadata: Record<string, unknown> | undefined): string | undefined {
  const zone = metadata?.zone ?? metadata?.gcpZone;
  if (typeof zone !== "string") return undefined;
  const parts = zone.trim().split("-");
  return parts.length > 1 ? parts.slice(0, -1).join("-") : undefined;
}

/**
 * Enroll (or re-read) this computer's tunnel into the account's network.
 *
 * Idempotent per device: calling it again with the same public key returns the
 * same tunnel and the same config, which is what lets a client call it on every
 * launch instead of tracking whether it has enrolled before. A *different*
 * public key for a known device means the client lost its private key — a
 * reinstall, a wiped Keychain — so the tunnel's keys are rotated in place,
 * keeping its id and its address inside the network. That address is what the
 * account's machines and any firewall rules know it by, so replacing the
 * tunnel instead of rotating it would silently change the device's identity on
 * the network.
 */
export function enrollVmTunnel(input: {
  readonly userId: string;
  readonly provider: ProviderId;
  readonly deviceId: string;
  readonly deviceFingerprint: string;
  readonly tunnelPurpose: "terminal" | "browser";
  readonly deviceName?: string | null;
  readonly modelIdentifier?: string | null;
  readonly osVersion?: string | null;
  readonly architecture?: string | null;
  readonly cmuxVersion?: string | null;
  readonly cmuxBuild?: string | null;
  readonly cmuxChannel?: string | null;
  readonly stackSessionId?: string | null;
  readonly sessionIssuedAt?: Date | null;
  readonly clientPublicKey: string;
  readonly teamIds?: readonly string[];
  /**
   * True only when `teamIds` is the caller's complete, freshly listed Stack
   * membership. Only then are attachments to other team networks detached; a
   * partial list (one selected team) must never cut the caller's other teams.
   */
  readonly teamIdsComplete?: boolean;
}) {
  return Effect.gen(function* () {
    const providers = yield* requirePrivateNetworkingGateway(input.provider);
    const repo = yield* requirePrivateAccessRepo(input.provider);
    const network = yield* requireOwnerNetwork({ userId: input.userId, provider: input.provider });
    const clientPublicKey = input.clientPublicKey.trim();
    if (input.stackSessionId && input.sessionIssuedAt) {
      const revokedSession = yield* repo.findBlockingRevokedAccessGrant({
        userId: input.userId,
        deviceId: input.deviceId,
        stackSessionId: input.stackSessionId,
        sessionIssuedAt: input.sessionIssuedAt,
      });
      if (revokedSession) {
        return yield* Effect.fail(new VmAccessGrantRevokedError({
          stackSessionId: input.stackSessionId,
        }));
      }
    }
    const accessGrant = yield* repo.upsertAccessGrant({
      userId: input.userId,
      deviceId: input.deviceId,
      reportedName: input.deviceName,
      modelIdentifier: input.modelIdentifier,
      osVersion: input.osVersion,
      architecture: input.architecture,
      cmuxVersion: input.cmuxVersion,
      cmuxBuild: input.cmuxBuild,
      cmuxChannel: input.cmuxChannel,
    });
    // The lease covers only this tunnel's peer mutation. Team network
    // reconciliation runs after it is released: it makes several provider
    // calls per team, and every build and tunnel role on this Mac waits on
    // the same lease, so holding it there answered them `vm_access_grant_busy`.
    // Attach and detach are idempotent per tunnel and network, and a revoke
    // that wins meanwhile deletes the tunnel, so a late attach is harmless.
    const enrolled = yield* withAccessGrantMutationLease(repo, accessGrant.id, Effect.gen(function* () {
      // Recheck after the lease. A revoke can win between the first session
      // check and the access-grant upsert; an old login must not continue.
      if (input.stackSessionId && input.sessionIssuedAt) {
        const revokedSession = yield* repo.findBlockingRevokedAccessGrant({
          userId: input.userId,
          deviceId: input.deviceId,
          stackSessionId: input.stackSessionId,
          sessionIssuedAt: input.sessionIssuedAt,
        });
        if (revokedSession) {
          return yield* Effect.fail(new VmAccessGrantRevokedError({
            stackSessionId: input.stackSessionId,
          }));
        }
        yield* repo.upsertAccessGrantSession({
          accessGrantId: accessGrant.id,
          userId: input.userId,
          stackSessionId: input.stackSessionId,
          sessionIssuedAt: input.sessionIssuedAt,
        });
      }

      const existing = yield* repo.findTunnel({
        userId: input.userId,
        deviceFingerprint: input.deviceFingerprint,
        tunnelPurpose: input.tunnelPurpose,
      });

      if (existing) {
        const live = yield* providers.getTunnel(
          input.provider,
          existing.providerTunnelId,
          network.providerNetworkId,
        );
        if (live) {
          const rotated = live.clientPublicKey.trim() !== clientPublicKey;
          const current = rotated
            ? yield* providers.rotateTunnelKey(
              input.provider,
              existing.providerTunnelId,
              clientPublicKey,
              network.providerNetworkId,
            )
            : live;
          const row = yield* repo.updateTunnel({
            id: existing.id,
            clientPublicKey: current.clientPublicKey,
            deviceName: input.deviceName ?? existing.deviceName,
            addressV4: current.addressV4,
            addressV6: current.addressV6,
            configIssued: true,
          });
          return { tunnel: current, row, flags: { created: false, rotated } };
        }
        // The control plane has a row for a tunnel the provider no longer has.
        yield* repo.revokeTunnel(existing.id);
      }

      const created = yield* providers.createTunnel(input.provider, {
        slug: tunnelSlugForDevice(input.userId, input.deviceFingerprint, input.tunnelPurpose),
        displayName: input.deviceName?.trim() || "cmux computer",
        clientPublicKey,
        networkId: network.providerNetworkId,
      });
      const row = yield* repo.insertTunnel({
        userId: input.userId,
        networkId: network.id,
        provider: input.provider,
        providerTunnelId: created.tunnel.id,
        accessGrantId: accessGrant.id,
        deviceFingerprint: input.deviceFingerprint,
        tunnelPurpose: input.tunnelPurpose,
        deviceName: input.deviceName ?? null,
        clientPublicKey: created.tunnel.clientPublicKey,
        addressV4: created.tunnel.addressV4,
        addressV6: created.tunnel.addressV6,
      });
      return { tunnel: created.tunnel, row, flags: { created: true, rotated: created.rotated } };
    }));
    const teamNetworks = yield* reconcileTunnelTeamNetworks({ providers, tunnel: enrolled.tunnel, provider: input.provider, homeNetworkId: network.providerNetworkId, teamIds: teamNetworkCandidates(input), detachStale: input.teamIdsComplete === true });
    // A revoke can win while the networks reconcile outside the lease. Never hand
    // back a config for a tunnel it deleted: the client enrolls again, and that
    // enrollment answers from the current grant (a new tunnel or `vm_access_revoked`).
    const current = yield* repo.findTunnel({
      userId: input.userId,
      deviceFingerprint: input.deviceFingerprint,
      tunnelPurpose: input.tunnelPurpose,
    });
    if (current?.id !== enrolled.row.id) {
      return yield* Effect.fail(new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }));
    }
    return describeTunnel(enrolled.tunnel, enrolled.row, network, enrolled.flags, teamNetworks);
  });
}

/** This computer's tunnel as it currently stands, without enrolling one. */
export function readVmTunnel(input: {
  readonly userId: string;
  readonly provider: ProviderId;
  readonly deviceFingerprint: string;
  readonly tunnelPurpose: "terminal" | "browser";
  readonly teamIds?: readonly string[];
  /** See `enrollVmTunnel`: detach other team networks only for a complete list. */
  readonly teamIdsComplete?: boolean;
}) {
  return Effect.gen(function* () {
    const providers = yield* requirePrivateNetworkingGateway(input.provider);
    const repo = yield* requirePrivateNetworkingRepo(input.provider);
    const network = yield* requireOwnerNetwork({ userId: input.userId, provider: input.provider });
    const existing = yield* repo.findTunnel({
      userId: input.userId,
      deviceFingerprint: input.deviceFingerprint,
      tunnelPurpose: input.tunnelPurpose,
    });
    if (!existing) {
      return yield* Effect.fail(
        new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }),
      );
    }
    const live = yield* providers.getTunnel(
      input.provider,
      existing.providerTunnelId,
      network.providerNetworkId,
    );
    if (!live) {
      yield* repo.revokeTunnel(existing.id);
      return yield* Effect.fail(
        new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }),
      );
    }
    // This read returns the config, so it is activity: the stale-tunnel reaper
    // must not remove a tunnel a client still reads. Best effort, because a
    // failed timestamp write must not fail the read.
    yield* repo.updateTunnel({ id: existing.id, configIssued: true }).pipe(Effect.ignore);
    const teamNetworks = yield* reconcileTunnelTeamNetworks({ providers, tunnel: live, provider: input.provider, homeNetworkId: network.providerNetworkId, teamIds: teamNetworkCandidates(input), detachStale: input.teamIdsComplete === true });
    return describeTunnel(live, existing, network, { created: false, rotated: false }, teamNetworks);
  });
}

/**
 * Unenroll a computer: the provider tunnel is deleted and the row marked
 * revoked. Any client still holding that config loses access immediately, which
 * is what makes this the sign-out and lost-laptop path.
 */
export function revokeVmTunnel(input: {
  readonly userId: string;
  readonly provider: ProviderId;
  readonly deviceFingerprint: string;
  readonly tunnelPurpose: "terminal" | "browser";
}) {
  return Effect.gen(function* () {
    const providers = yield* requirePrivateNetworkingGateway(input.provider);
    const repo = yield* requirePrivateNetworkingRepo(input.provider);
    const existing = yield* repo.findTunnel({
      userId: input.userId,
      deviceFingerprint: input.deviceFingerprint,
      tunnelPurpose: input.tunnelPurpose,
    });
    if (!existing) return { revoked: false } as const;
    // Provider first: a row revoked before the provider call would leave a live
    // tunnel nothing points at, and the config the client holds would keep
    // working with no record that it exists.
    yield* providers.deleteTunnel(input.provider, existing.providerTunnelId);
    const revoked = yield* repo.revokeTunnel(existing.id);
    return { revoked } as const;
  });
}

/** Attach a caller-owned tunnel to its owner network. The network id is checked
 * against the durable owner mapping so callers cannot use this seam to attach
 * a tunnel to another account's VPC. */
export function attachVmTunnelNetwork(input: {
  readonly userId: string;
  readonly provider: ProviderId;
  readonly deviceFingerprint: string;
  readonly tunnelPurpose: "terminal" | "browser";
  readonly networkId: string;
}) {
  return Effect.gen(function* () {
    const providers = yield* requirePrivateNetworkingGateway(input.provider);
    const repo = yield* requirePrivateNetworkingRepo(input.provider);
    const network = yield* requireOwnerNetwork({ userId: input.userId, provider: input.provider });
    if (network.providerNetworkId !== input.networkId) return yield* Effect.fail(new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }));
    const tunnel = yield* repo.findTunnel({ userId: input.userId, deviceFingerprint: input.deviceFingerprint, tunnelPurpose: input.tunnelPurpose });
    if (!tunnel) return yield* Effect.fail(new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }));
    if (!providers.attachTunnelNetwork) return yield* Effect.fail(new VmPrivateNetworkUnavailableError({ provider: input.provider, reason: "tunnel attachment is unavailable" }));
    const attachment = yield* providers.attachTunnelNetwork(input.provider, tunnel.providerTunnelId, input.networkId);
    return { tunnelId: tunnel.providerTunnelId, ...attachment };
  });
}

export function detachVmTunnelNetwork(input: {
  readonly userId: string;
  readonly provider: ProviderId;
  readonly deviceFingerprint: string;
  readonly tunnelPurpose: "terminal" | "browser";
  readonly networkId: string;
}) {
  return Effect.gen(function* () {
    const providers = yield* requirePrivateNetworkingGateway(input.provider);
    const repo = yield* requirePrivateNetworkingRepo(input.provider);
    const network = yield* requireOwnerNetwork({ userId: input.userId, provider: input.provider });
    if (network.providerNetworkId !== input.networkId) return yield* Effect.fail(new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }));
    const tunnel = yield* repo.findTunnel({ userId: input.userId, deviceFingerprint: input.deviceFingerprint, tunnelPurpose: input.tunnelPurpose });
    if (!tunnel) return yield* Effect.fail(new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }));
    if (!providers.detachTunnelNetwork) return yield* Effect.fail(new VmPrivateNetworkUnavailableError({ provider: input.provider, reason: "tunnel detachment is unavailable" }));
    yield* providers.detachTunnelNetwork(input.provider, tunnel.providerTunnelId, input.networkId);
    return { detached: true as const, tunnelId: tunnel.providerTunnelId, networkId: input.networkId };
  });
}

export function rotateVmTunnelKey(input: {
  readonly userId: string;
  readonly provider: ProviderId;
  readonly deviceFingerprint: string;
  readonly tunnelPurpose: "terminal" | "browser";
  readonly clientPublicKey: string;
}) {
  return Effect.gen(function* () {
    const providers = yield* requirePrivateNetworkingGateway(input.provider);
    const repo = yield* requirePrivateNetworkingRepo(input.provider);
    const network = yield* requireOwnerNetwork({ userId: input.userId, provider: input.provider });
    const tunnel = yield* repo.findTunnel({ userId: input.userId, deviceFingerprint: input.deviceFingerprint, tunnelPurpose: input.tunnelPurpose });
    if (!tunnel) return yield* Effect.fail(new VmTunnelNotFoundError({ deviceFingerprint: input.deviceFingerprint }));
    if (!isWireGuardPublicKey(input.clientPublicKey)) return yield* Effect.fail(new VmPrivateNetworkUnavailableError({ provider: input.provider, reason: "invalid WireGuard public key" }));
    const live = yield* providers.rotateTunnelKey(input.provider, tunnel.providerTunnelId, input.clientPublicKey.trim(), network.providerNetworkId);
    yield* repo.updateTunnel({ id: tunnel.id, clientPublicKey: live.clientPublicKey, addressV4: live.addressV4, addressV6: live.addressV6, configIssued: true });
    return { tunnelId: live.id, networkId: network.providerNetworkId, clientPublicKey: live.clientPublicKey, serverPublicKey: live.serverPublicKey, clientConfig: live.clientConfig };
  });
}

/** A tunnel replaced on its Mac is reaped after this many days with no enrollment or config read. */
export const DEFAULT_VM_TUNNEL_STALE_AFTER_DAYS = 30;
const DAY_MS = 24 * 60 * 60 * 1000;
const TUNNEL_REAP_BATCH_LIMIT = 25;
// The reconcile cron runs other work first; this pass stays well inside a
// 60-second function budget even when every provider call is slow.
const TUNNEL_REAP_BUDGET_MS = 20_000;
const TUNNEL_REAP_DELETE_TIMEOUT_MS = 10_000;

/** The stale window, from `CMUX_VM_TUNNEL_STALE_AFTER_DAYS` when it is a positive number. */
export function vmTunnelStaleAfterMs(env: Readonly<Record<string, string | undefined>> = process.env): number {
  const days = Number(env.CMUX_VM_TUNNEL_STALE_AFTER_DAYS);
  return (Number.isFinite(days) && days > 0 ? days : DEFAULT_VM_TUNNEL_STALE_AFTER_DAYS) * DAY_MS;
}

export type VmTunnelReapResult = {
  readonly candidates: number;
  readonly reaped: number;
  readonly skipped: number;
  readonly failed: number;
  readonly budgetExhausted: boolean;
};

/** When a tunnel was last enrolled or had its config read; mirrors the repository query. */
function tunnelLastActivityMs(row: CloudVmTunnelRow): number {
  return Math.max(row.updatedAt.getTime(), (row.lastConfigIssuedAt ?? row.createdAt).getTime());
}

/**
 * Frees private-network addresses held by abandoned tunnels. Every dogfood
 * build and reinstall enrolls a new per-installation tunnel and nothing
 * removed the old ones, so a network filled up. A tunnel is reaped only when
 * it has had no enrollment or config read for the stale window AND a newer
 * tunnel of the same purpose on the same Mac replaced it; the newest tunnel
 * per Mac is never reaped. Removal holds the Mac's mutation lease, rechecks
 * the row, and goes through {@link revokeVmTunnel}. Never fails: counts are
 * returned and logged, and anything skipped is retried on the next run.
 */
export function reapStaleVmTunnels(input: {
  readonly now?: () => number;
  readonly staleAfterMs?: number;
  readonly limit?: number;
  readonly budgetMs?: number;
} = {}): Effect.Effect<VmTunnelReapResult, never, VmRepository | VmProviderGateway> {
  const empty: VmTunnelReapResult = { candidates: 0, reaped: 0, skipped: 0, failed: 0, budgetExhausted: false };
  return Effect.gen(function* () {
    const repo = yield* VmRepository;
    const access = privateAccessRepo(repo);
    const listCandidates = repo.listStaleTunnelCandidates;
    if (!access || !listCandidates) return empty;
    const now = input.now ?? Date.now;
    const startedAt = now();
    const inactiveBefore = new Date(startedAt - (input.staleAfterMs ?? vmTunnelStaleAfterMs()));
    const candidates = yield* listCandidates({ inactiveBefore, limit: input.limit ?? TUNNEL_REAP_BATCH_LIMIT });
    const counts = { reaped: 0, skipped: 0, failed: 0 };
    let budgetExhausted = false;
    for (const row of candidates) {
      if (now() - startedAt >= (input.budgetMs ?? TUNNEL_REAP_BUDGET_MS)) {
        budgetExhausted = true;
        break;
      }
      const outcome = yield* reapStaleTunnel(access, row, inactiveBefore);
      counts[outcome] += 1;
    }
    const result = { candidates: candidates.length, ...counts, budgetExhausted };
    yield* Effect.logInfo("Cloud stale tunnel reap finished", result);
    return result;
  }).pipe(Effect.catchAllCause((cause) =>
    Effect.logWarning("Cloud stale tunnel reap failed", { cause }).pipe(Effect.as(empty))));
}

function reapStaleTunnel(
  repo: PrivateAccessRepo,
  row: CloudVmTunnelRow,
  inactiveBefore: Date,
): Effect.Effect<"reaped" | "skipped" | "failed", never, VmRepository | VmProviderGateway> {
  const reap = withAccessGrantMutationLease(repo, row.accessGrantId, Effect.gen(function* () {
    // An enrollment can refresh the row between the query and the lease.
    const current = yield* repo.findTunnel({
      userId: row.userId,
      deviceFingerprint: row.deviceFingerprint,
      tunnelPurpose: row.tunnelPurpose,
    });
    if (!current || current.id !== row.id || tunnelLastActivityMs(current) >= inactiveBefore.getTime()) {
      return "skipped" as const;
    }
    const { revoked } = yield* revokeVmTunnel({
      userId: row.userId,
      provider: row.provider,
      deviceFingerprint: row.deviceFingerprint,
      tunnelPurpose: row.tunnelPurpose,
    }).pipe(Effect.timeoutFail({
      duration: TUNNEL_REAP_DELETE_TIMEOUT_MS,
      onTimeout: () => new Error("stale tunnel delete deadline"),
    }));
    return revoked ? "reaped" as const : "skipped" as const;
  }));
  return reap.pipe(Effect.catchAll((error) => error instanceof VmAccessGrantMutationBusyError
    ? Effect.succeed("skipped" as const)
    : Effect.logWarning("Cloud stale tunnel reap skipped a tunnel", {
      tunnelId: row.id,
      errorDescription: privateNetworkErrorDescription(error),
    }).pipe(Effect.as("failed" as const))));
}

/** A personal network with no machine or tunnel is reaped after this many idle days. */
export const DEFAULT_VM_NETWORK_IDLE_AFTER_DAYS = 14;
const NETWORK_REAP_BATCH_LIMIT = 100;
// Runs inside the hourly vm-reaper cron (300 s) after the report-only pass.
const NETWORK_REAP_BUDGET_MS = 120_000;
const NETWORK_REAP_DELETE_TIMEOUT_MS = 10_000;

export type VmNetworkReapMode = "off" | "dry-run" | "on";

/**
 * `CMUX_VM_NETWORK_REAP`: "on" deletes, "off" skips the pass, anything else
 * (including unset) is a dry run that only counts and logs candidates.
 */
export function vmNetworkReapMode(env: Readonly<Record<string, string | undefined>> = process.env): VmNetworkReapMode {
  const value = env.CMUX_VM_NETWORK_REAP?.trim().toLowerCase();
  if (value === "on") return "on";
  if (value === "off") return "off";
  return "dry-run";
}

/** The idle window, from `CMUX_VM_NETWORK_IDLE_AFTER_DAYS` when it is a positive number. */
export function vmNetworkIdleAfterMs(env: Readonly<Record<string, string | undefined>> = process.env): number {
  const days = Number(env.CMUX_VM_NETWORK_IDLE_AFTER_DAYS);
  return (Number.isFinite(days) && days > 0 ? days : DEFAULT_VM_NETWORK_IDLE_AFTER_DAYS) * DAY_MS;
}

/** Per-pass cap, from `CMUX_VM_NETWORK_REAP_LIMIT` when it is a positive integer. */
export function vmNetworkReapLimit(env: Readonly<Record<string, string | undefined>> = process.env): number {
  const limit = Number(env.CMUX_VM_NETWORK_REAP_LIMIT);
  return Number.isInteger(limit) && limit > 0 ? limit : NETWORK_REAP_BATCH_LIMIT;
}

export type VmNetworkReapResult = {
  readonly mode: VmNetworkReapMode;
  /** Every idle candidate right now, uncapped (null when the count is unavailable). */
  readonly idleTotal: number | null;
  /** Candidates this pass looked at (at most the per-pass cap). */
  readonly candidates: number;
  readonly deleted: number;
  readonly skipped: number;
  readonly failed: number;
  readonly budgetExhausted: boolean;
};

/**
 * Deletes personal private networks nothing uses. Every owner gets one
 * Freestyle network on their first machine and, before this pass, it was
 * deleted only with the account, so networks piled up for every owner who
 * ever made a machine. A network outlives each single machine on purpose
 * (the owner's Macs keep their tunnels and the next machine reuses it), so
 * it is removed only once its owner has had no live machine, no machine
 * change and no live tunnel for the idle window. The row is deleted first
 * under the owner's network lock with the candidate check repeated, then the
 * provider network; if the provider refuses (a member joined) or fails, the
 * row is restored, and a later create also recovers it by slug. Never fails.
 */
export function reapIdleVmNetworks(input: {
  readonly now?: () => number;
  readonly mode?: VmNetworkReapMode;
  readonly idleAfterMs?: number;
  readonly limit?: number;
  readonly budgetMs?: number;
} = {}): Effect.Effect<VmNetworkReapResult, never, VmRepository | VmProviderGateway> {
  const mode = input.mode ?? vmNetworkReapMode();
  const empty: VmNetworkReapResult = {
    mode, idleTotal: null, candidates: 0, deleted: 0, skipped: 0, failed: 0, budgetExhausted: false,
  };
  return Effect.gen(function* () {
    if (mode === "off") return empty;
    const repo = yield* VmRepository;
    const gateway = yield* VmProviderGateway;
    const listCandidates = repo.listIdleNetworkCandidates;
    const deleteRow = repo.deleteIdleNetwork;
    if (!listCandidates || !deleteRow || !gateway.deleteNetwork) return empty;
    const now = input.now ?? Date.now;
    const startedAt = now();
    const idleBefore = new Date(startedAt - (input.idleAfterMs ?? vmNetworkIdleAfterMs()));
    const idleTotal = repo.countIdleNetworkCandidates
      ? yield* repo.countIdleNetworkCandidates({ idleBefore })
      : null;
    const candidates = yield* listCandidates({ idleBefore, limit: input.limit ?? vmNetworkReapLimit() });
    const counts = { deleted: 0, skipped: 0, failed: 0 };
    let budgetExhausted = false;
    if (mode === "on") {
      for (const row of candidates) {
        if (now() - startedAt >= (input.budgetMs ?? NETWORK_REAP_BUDGET_MS)) {
          budgetExhausted = true;
          break;
        }
        const outcome = yield* reapIdleNetwork(repo, gateway, row, idleBefore);
        counts[outcome] += 1;
      }
    }
    const result: VmNetworkReapResult = { mode, idleTotal, candidates: candidates.length, ...counts, budgetExhausted };
    yield* Effect.logInfo("Cloud idle network reap finished", result);
    return result;
  }).pipe(Effect.catchAllCause((cause) =>
    Effect.logWarning("Cloud idle network reap failed", { cause }).pipe(Effect.as(empty))));
}

function reapIdleNetwork(
  repo: VmRepositoryShape,
  gateway: VmProviderGatewayShape,
  row: CloudVmNetworkRow,
  idleBefore: Date,
): Effect.Effect<"deleted" | "skipped" | "failed", never> {
  return Effect.gen(function* () {
    // A machine or tunnel can arrive between the query and here.
    const removed = yield* repo.deleteIdleNetwork!({ id: row.id, idleBefore });
    if (!removed) return "skipped" as const;
    const providerDelete = yield* gateway.deleteNetwork!(row.provider, row.providerNetworkId).pipe(
      Effect.timeoutFail({
        duration: NETWORK_REAP_DELETE_TIMEOUT_MS,
        onTimeout: () => new Error("idle network delete deadline"),
      }),
      Effect.either,
    );
    if (providerDelete._tag === "Right") return "deleted" as const;
    // Keep the row pointing at the network the provider still has. The upsert
    // is idempotent by (owner, provider), so a create that re-provisioned the
    // row meanwhile converges on the same network.
    if (repo.upsertNetwork) yield* repo.upsertNetwork({
      userId: row.userId,
      provider: row.provider,
      providerNetworkId: row.providerNetworkId,
      slug: row.slug,
      cidr: row.cidr,
      cidrV6: row.cidrV6,
    });
    yield* Effect.logWarning("Cloud idle network reap kept a network", {
      networkId: row.id,
      errorDescription: privateNetworkErrorDescription(providerDelete.left),
    });
    return "failed" as const;
  }).pipe(Effect.catchAll((error) => Effect.logWarning("Cloud idle network reap skipped a network", {
    networkId: row.id,
    errorDescription: privateNetworkErrorDescription(error),
  }).pipe(Effect.as("failed" as const))));
}

/** Revoke one Mac and every Freestyle peer owned by its Cloud access grant. */
export function revokeVmAccessGrant(input: {
  readonly userId: string;
  readonly accessGrantId?: string;
  readonly deviceId?: string;
  /**
   * Also revoke the grant's Stack sessions: they are queued in the same
   * transaction as the grant revocation; the first retry is due at this time.
   * The Mac's own sign-out path omits it and revokes only its own session.
   */
  readonly revokeStackSessions?: { readonly firstRetryAt: Date };
}) {
  return Effect.gen(function* () {
    const repo = yield* requirePrivateAccessRepo("freestyle");
    const grant = yield* repo.findAccessGrant({
      userId: input.userId,
      accessGrantId: input.accessGrantId,
      deviceId: input.deviceId,
    });
    if (!grant) return { revoked: false, accessGrantId: null, stackSessionIds: [] as string[] } as const;
    return yield* withAccessGrantMutationLease(repo, grant.id, Effect.gen(function* () {
      const gateway = yield* VmProviderGateway;
      const tunnels = yield* repo.listAccessGrantTunnels(grant.id);
      for (const tunnel of tunnels) {
        if (gateway.deleteTunnel) {
          yield* gateway.deleteTunnel(tunnel.provider, tunnel.providerTunnelId);
        }
        yield* repo.revokeTunnel(tunnel.id);
      }
      const { revoked, stackSessionIds } = yield* repo.revokeAccessGrant({
        id: grant.id,
        revokeStackSessions: input.revokeStackSessions
          ? { userId: input.userId, firstRetryAt: input.revokeStackSessions.firstRetryAt }
          : null,
      });
      return { revoked, accessGrantId: grant.id, stackSessionIds: [...stackSessionIds] } as const;
    }));
  });
}

/** Cloud-only Mac records for cmux.com. No iOS or Iroh rows are read. */
export function listVmAccessGrants(input: { readonly userId: string }) {
  return Effect.gen(function* () {
    const repo = yield* VmRepository;
    const grants = repo.listUserAccessGrants
      ? yield* repo.listUserAccessGrants(input.userId)
      : [];
    const tunnels = repo.listUserTunnels
      ? yield* repo.listUserTunnels(input.userId)
      : [];
    return grants.map((grant) => ({
      id: grant.id,
      deviceId: grant.deviceId,
      name: grant.displayName ?? grant.reportedName ?? "Mac",
      reportedName: grant.reportedName,
      displayName: grant.displayName,
      modelIdentifier: grant.modelIdentifier,
      osVersion: grant.osVersion,
      architecture: grant.architecture,
      cmuxVersion: grant.cmuxVersion,
      cmuxBuild: grant.cmuxBuild,
      cmuxChannel: grant.cmuxChannel,
      createdAt: grant.createdAt.getTime(),
      lastControlPlaneAt: grant.lastControlPlaneAt.getTime(),
      tunnelPurposes: tunnels
        .filter((tunnel) => tunnel.accessGrantId === grant.id)
        .map((tunnel) => tunnel.tunnelPurpose)
        .sort(),
    }));
  });
}

export function renameVmAccessGrant(input: {
  readonly userId: string;
  readonly accessGrantId: string;
  readonly displayName: string | null;
}) {
  return Effect.gen(function* () {
    const repo = yield* requirePrivateAccessRepo("freestyle");
    return yield* repo.renameAccessGrant({
      id: input.accessGrantId,
      userId: input.userId,
      displayName: input.displayName,
    });
  });
}

/** Every computer currently enrolled on the account, for a "your computers" list. */
export function listVmTunnels(input: { readonly userId: string }) {
  return Effect.gen(function* () {
    const repo = yield* VmRepository;
    const rows = repo.listUserTunnels ? yield* repo.listUserTunnels(input.userId) : [];
    return rows.map((row) => ({
      tunnelId: row.providerTunnelId,
      accessGrantId: row.accessGrantId,
      provider: row.provider,
      deviceFingerprint: row.deviceFingerprint,
      tunnelPurpose: row.tunnelPurpose,
      deviceName: row.deviceName,
      addressV4: row.addressV4,
      addressV6: row.addressV6,
      createdAt: row.createdAt.getTime(),
      lastConfigIssuedAt: row.lastConfigIssuedAt?.getTime() ?? null,
    }));
  });
}

/**
 * Account-deletion cleanup: delete every provider tunnel and the account's
 * network, then the rows. Failure-tolerant in the same spirit as the rest of
 * the deletion flow — a provider resource that is already gone counts as
 * cleaned, and a network delete that fails because the provider still holds
 * attached machines is retried by the caller's next deletion pass.
 */
export function deletePrivateNetworkingForAccountDeletion(userId: string) {
  return Effect.gen(function* () {
    const repo = privateNetworkingRepo(yield* VmRepository);
    const gateway = yield* VmProviderGateway;
    const repoFull = yield* VmRepository;
    if (!repo || !repoFull.deleteNetwork) return { tunnels: 0, networks: 0 };

    let tunnels = 0;
    const rows = yield* repo.listUserTunnels(userId);
    for (const row of rows) {
      if (gateway.deleteTunnel) {
        yield* gateway.deleteTunnel(row.provider, row.providerTunnelId);
      }
      yield* repo.revokeTunnel(row.id);
      tunnels += 1;
    }

    let networks = 0;
    // One network per provider; Freestyle is the only provider today, and the
    // list stays a list so a future second provider extends it rather than
    // rediscovering this loop.
    const providers: readonly ProviderId[] = ["freestyle"];
    for (const provider of providers) {
      const network = yield* repo.findNetwork(userId, provider);
      if (!network) continue;
      if (gateway.deleteNetwork) {
        // Every machine and tunnel must already be gone or the provider
        // refuses; the caller sequences this after VM destroy for that reason.
        yield* gateway.deleteNetwork(provider, network.providerNetworkId);
      }
      yield* repoFull.deleteNetwork(network.id);
      networks += 1;
    }
    return { tunnels, networks };
  });
}

function requirePrivateNetworkingGateway(provider: ProviderId) {
  return Effect.gen(function* () {
    const gateway = privateNetworkingGateway(yield* VmProviderGateway, provider);
    if (!gateway) {
      return yield* Effect.fail(
        new VmPrivateNetworkUnavailableError({
          provider,
          reason: `${provider} does not serve private networks`,
        }),
      );
    }
    return gateway;
  });
}

function requirePrivateNetworkingRepo(provider: ProviderId) {
  return Effect.gen(function* () {
    const repo = privateNetworkingRepo(yield* VmRepository);
    if (!repo) {
      return yield* Effect.fail(
        new VmPrivateNetworkUnavailableError({
          provider,
          reason: "the VM repository composition has no private-network state",
        }),
      );
    }
    return repo;
  });
}

function requirePrivateAccessRepo(provider: ProviderId) {
  return Effect.gen(function* () {
    const repo = privateAccessRepo(yield* VmRepository);
    if (!repo) {
      return yield* Effect.fail(
        new VmPrivateNetworkUnavailableError({
          provider,
          reason: "the VM repository composition has no Cloud access grant state",
        }),
      );
    }
    return repo;
  });
}

export function privateNetworkErrorDescription(error: unknown): string {
  const parts: string[] = [];
  const seen = new Set<unknown>();
  let current: unknown = error;
  for (let depth = 0; depth < 8 && current && !seen.has(current); depth += 1) {
    seen.add(current);
    if (typeof current !== "object") {
      if (typeof current === "string" && current.trim()) parts.push(current.trim());
      break;
    }
    const record = current as {
      readonly message?: unknown;
      readonly cause?: unknown;
      readonly code?: unknown;
      readonly status?: unknown;
      readonly statusCode?: unknown;
      readonly body?: { readonly code?: unknown };
      readonly response?: { readonly status?: unknown };
    };
    const status = [record.status, record.statusCode, record.response?.status].find((value): value is number => typeof value === "number");
    const code = typeof record.code === "string" || typeof record.code === "number"
      ? String(record.code)
      : typeof record.body?.code === "string" || typeof record.body?.code === "number"
        ? String(record.body.code)
        : undefined;
    const message = typeof record.message === "string" ? record.message.trim() : "";
    const detail = [status === undefined ? undefined : `status=${status}`, code ? `code=${code}` : undefined, message || undefined]
      .filter((value): value is string => value !== undefined)
      .join(" ");
    if (detail) parts.push(detail.slice(0, 300));
    current = record.cause;
  }
  return (parts.join(" <- ") || "unknown provider failure").slice(0, 1_000);
}

/** The caller's teams whose networks a tunnel should join; the personal team has none. */
function teamNetworkCandidates(input: { readonly userId: string; readonly teamIds?: readonly string[] }): readonly string[] | undefined {
  return input.teamIds?.filter((teamId) => teamId !== input.userId);
}

/**
 * Attach the tunnel to the network of every team the caller belongs to, and,
 * when the caller's complete membership is known, detach it from team networks
 * the caller has left. The provider's attachment
 * list is the record: a tunnel is attached exactly when Freestyle says so, and
 * deleting a tunnel removes its attachments with it.
 *
 * A failed attach is logged and skipped so enrollment never fails on it. When
 * the team list is partial, or a team network lookup fails, stale attachments
 * are kept, because the missing team might be one the caller still belongs to.
 * Removal is handled by the Stack membership webhook and the reconcile cron.
 */
function reconcileTunnelTeamNetworks(input: {
  readonly providers: PrivateNetworkingGateway;
  readonly tunnel: ProviderTunnel;
  readonly provider: ProviderId;
  readonly homeNetworkId: string;
  readonly teamIds?: readonly string[];
  /** Detach networks outside `teamIds`; only safe when `teamIds` is complete. */
  readonly detachStale: boolean;
}): Effect.Effect<TeamNetwork[], never> {
  return Effect.gen(function* () {
    const { getNetwork, attachTunnelNetwork } = input.providers;
    if (!input.teamIds || !getNetwork || !attachTunnelNetwork) return [];
    const lookups = yield* Effect.forEach(input.teamIds, (teamId) => {
      const slug = networkSlugForTeam(teamId);
      return getNetwork(input.provider, slug).pipe(
        Effect.map((network) => network ? teamNetworkFromProvider(network, slug) : null),
        Effect.either,
      );
    }, { concurrency: 4 });
    const lookupFailed = lookups.some((lookup) => lookup._tag === "Left");
    const desired = lookups.flatMap((lookup) => lookup._tag === "Right" && lookup.right ? [lookup.right] : []);
    const live = new Set((input.tunnel.attachments ?? []).map((attachment) => attachment.networkId));
    const attached: TeamNetwork[] = [];
    for (const network of desired) {
      if (live.has(network.providerNetworkId)) {
        attached.push(network);
        continue;
      }
      const ok = yield* attachTunnelNetwork(input.provider, input.tunnel.id, network.providerNetworkId).pipe(
        Effect.as(true),
        Effect.catchAll((error) => Effect.logWarning("Cloud team tunnel attachment skipped", {
          networkId: network.providerNetworkId,
          overlap: isProviderTunnelNetworkOverlap(error),
          errorDescription: privateNetworkErrorDescription(error),
          error,
        }).pipe(Effect.as(false))),
      );
      if (ok) attached.push(network);
    }
    const detach = input.providers.detachTunnelNetwork;
    if (!input.detachStale || lookupFailed || !detach) return attached;
    // Only the home network and team networks are ever attached, so any other
    // attachment belongs to a team the caller has left.
    const keep = new Set([input.homeNetworkId, ...desired.map((network) => network.providerNetworkId)]);
    for (const networkId of live) {
      if (keep.has(networkId)) continue;
      yield* detach(input.provider, input.tunnel.id, networkId).pipe(
        Effect.catchAll((error) => Effect.logWarning("Cloud stale team tunnel attachment cleanup skipped", {
          networkId,
          errorDescription: privateNetworkErrorDescription(error),
          error,
        })),
      );
    }
    return attached;
  });
}

function describeTunnel(
  tunnel: import("./drivers").ProviderTunnel,
  row: CloudVmTunnelRow,
  network: CloudVmNetworkRow,
  flags: { readonly created: boolean; readonly rotated: boolean },
  teamNetworks: readonly TeamNetwork[] = [],
): VmTunnelDescriptor {
  return {
    accessGrantId: row.accessGrantId,
    tunnelId: tunnel.id,
    provider: row.provider,
    deviceFingerprint: row.deviceFingerprint,
    tunnelPurpose: row.tunnelPurpose,
    deviceName: row.deviceName,
    clientConfig: tunnel.clientConfig,
    clientPublicKey: tunnel.clientPublicKey,
    serverPublicKey: tunnel.serverPublicKey,
    endpointHost: tunnel.endpointHost,
    endpointPort: tunnel.endpointPort,
    routes: tunnel.routes,
    addressV4: tunnel.addressV4,
    addressV6: tunnel.addressV6,
    network: {
      id: network.providerNetworkId,
      cidr: network.cidr,
      cidrV6: network.cidrV6,
    },
    networks: [
      { id: network.providerNetworkId, cidr: network.cidr, cidrV6: network.cidrV6, scope: "user" as const },
      ...teamNetworks.map((team) => ({ id: team.providerNetworkId, cidr: team.cidr, cidrV6: team.cidrV6, scope: "team" as const })),
    ],
    created: flags.created,
    rotated: flags.rotated,
  };
}
