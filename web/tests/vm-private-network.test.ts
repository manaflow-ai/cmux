import { describe, expect, test } from "bun:test";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import {
  enrollVmTunnel,
  isWireGuardPublicKey,
  networkSlugForTeam,
  networkSlugForUser,
  privateNetworkErrorDescription,
  readVmTunnel,
  resolveOwnerNetwork,
  revokeVmAccessGrant,
  revokeVmTunnel,
  teamNetworkCidr,
  teamNetworkCidrCandidates,
  tunnelSlugForDevice,
} from "../services/vms/privateNetwork";
import {
  VmAccessGrantMutationBusyError,
  VmAccessGrantRevokedError,
  VmPrivateNetworkUnavailableError,
  VmProviderOperationError,
  VmTunnelNotFoundError,
} from "../services/vms/errors";
import { ProviderError, ProviderTunnelNetworkOverlapError, SecretBytes } from "../services/vms/drivers";
import type {
  CreateProviderTunnelOptions,
  ProviderNetwork,
  ProviderTunnel,
  ProviderTunnelAttachment,
} from "../services/vms/drivers";
import { VmProviderGateway, type VmProviderGatewayShape } from "../services/vms/providerGateway";
import { listTeamMemberIdsWithTimeout, vmClientRoutesTeamNetworks } from "../services/vms/teamDirectory";
import { createVmFirewallRule, deleteVmFirewallRule, getVmFirewallRule, listVmFirewallRules } from "../services/vms/workflows";
import * as Cause from "effect/Cause";
import * as Exit from "effect/Exit";
import {
  VmRepository,
  type CloudVmAccessGrantRow,
  type CloudVmNetworkRow,
  type CloudVmTunnelRow,
  type VmRepositoryShape,
} from "../services/vms/repository";

// A valid base64 32-byte key (all zero bytes) for shape-level tests.
const CLIENT_KEY = Buffer.alloc(32, 1).toString("base64");
const OTHER_KEY = Buffer.alloc(32, 2).toString("base64");

function ipv4ToInt(address: string): number {
  return address.split(".").reduce((value, octet) => value * 256 + Number(octet), 0);
}

const NETWORK: ProviderNetwork = {
  id: "vpc-test-1",
  slug: "cmux-net-abc",
  cidr: "10.40.0.0/24",
  cidrV6: "fd00:40::/64",
};

function providerTunnel(overrides: Partial<ProviderTunnel> = {}): ProviderTunnel {
  return {
    id: "tun-test-1",
    clientConfig: "[Interface]\nPrivateKey =\n[Peer]\n",
    clientPublicKey: CLIENT_KEY,
    serverPublicKey: "server-key",
    endpointHost: "vpn.freestyle.sh",
    endpointPort: 51820,
    routes: ["10.0.0.0/8", "fd00::/8"],
    addressV4: "10.40.0.2",
    addressV6: "fd00:40::2",
    ...overrides,
  };
}

function networkRow(overrides: Partial<CloudVmNetworkRow> = {}): CloudVmNetworkRow {
  return {
    id: "00000000-0000-4000-8000-0000000000aa",
    userId: "user-1",
    provider: "freestyle",
    providerNetworkId: NETWORK.id,
    slug: NETWORK.slug,
    cidr: NETWORK.cidr,
    cidrV6: NETWORK.cidrV6,
    createdAt: new Date(),
    updatedAt: new Date(),
    ...overrides,
  };
}

const TEAM_NETWORK: ProviderNetwork = {
  id: "vpc-team",
  slug: networkSlugForTeam("team-1"),
  cidr: "10.50.0.0/24",
  cidrV6: "fd50::/64",
};

function tunnelRow(overrides: Partial<CloudVmTunnelRow> = {}): CloudVmTunnelRow {
  return {
    id: "00000000-0000-4000-8000-0000000000bb",
    userId: "user-1",
    networkId: "00000000-0000-4000-8000-0000000000aa",
    accessGrantId: "00000000-0000-4000-8000-0000000000c1",
    provider: "freestyle",
    providerTunnelId: "tun-test-1",
    deviceFingerprint: "device-1",
    tunnelPurpose: "browser",
    deviceName: "Test Mac",
    clientPublicKey: CLIENT_KEY,
    addressV4: "10.40.0.2",
    addressV6: "fd00:40::2",
    createdAt: new Date(),
    updatedAt: new Date(),
    lastConfigIssuedAt: new Date(),
    revokedAt: null,
    ...overrides,
  };
}

function accessGrantRow(overrides: Partial<CloudVmAccessGrantRow> = {}): CloudVmAccessGrantRow {
  return {
    id: "00000000-0000-4000-8000-0000000000c1",
    userId: "user-1",
    deviceId: "mac-stable-1",
    reportedName: "Test Mac",
    displayName: null,
    modelIdentifier: "Mac15,6",
    osVersion: "26.0",
    architecture: "arm64",
    cmuxVersion: "0.65.0",
    cmuxBuild: "103",
    cmuxChannel: "nightly",
    createdAt: new Date(),
    updatedAt: new Date(),
    lastControlPlaneAt: new Date(),
    mutationLeaseId: null,
    mutationLeaseExpiresAt: null,
    revokedAt: null,
    ...overrides,
  };
}

type GatewayCalls = {
  ensureNetwork: number;
  getNetwork: number;
  getNetworkIds: string[];
  createTunnel: CreateProviderTunnelOptions[];
  rotateTunnelKey: string[];
  deleteTunnel: string[];
  attachTunnelNetwork: string[];
  detachTunnelNetwork: string[];
};

function testGateway(options: {
  calls?: GatewayCalls;
  getTunnel?: ProviderTunnel | null;
  network?: ProviderNetwork;
  teamNetworks?: readonly ProviderNetwork[];
  getNetworkFailure?: (networkIdOrSlug: string) => boolean;
  supports?: boolean;
  attachTunnelNetwork?: (networkId: string) => Effect.Effect<ProviderTunnelAttachment, VmProviderOperationError>;
  detachTunnelNetwork?: (networkId: string) => Effect.Effect<void, VmProviderOperationError>;
} = {}): VmProviderGatewayShape {
  const calls = options.calls;
  const network = options.network ?? NETWORK;
  return {
    create: () => Effect.die("unused"),
    destroy: () => Effect.void,
    exec: () => Effect.die("unused"),
    openAttach: () => Effect.die("unused"),
    openSSH: () => Effect.die("unused"),
    revokeSSHIdentity: () => Effect.void,
    supportsPrivateNetworking: () => options.supports ?? true,
    ensureNetwork: () =>
      Effect.sync(() => {
        if (calls) calls.ensureNetwork += 1;
        return network;
      }),
    getNetwork: (_provider, networkIdOrSlug) => {
      if (calls) {
        calls.getNetwork += 1;
        calls.getNetworkIds.push(networkIdOrSlug);
      }
      if (options.getNetworkFailure?.(networkIdOrSlug)) {
        return Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "getNetwork", cause: new Error("unavailable") }));
      }
      if (network.id === networkIdOrSlug) return Effect.succeed(network);
      return Effect.succeed(options.teamNetworks?.find((team) => team.id === networkIdOrSlug || team.slug === networkIdOrSlug) ?? null);
    },
    deleteNetwork: () => Effect.void,
    createTunnel: (_provider, createOptions) =>
      Effect.sync(() => {
        calls?.createTunnel.push(createOptions);
        return {
          tunnel: providerTunnel({ clientPublicKey: createOptions.clientPublicKey }),
          created: true,
          rotated: false,
        };
      }),
    getTunnel: () => Effect.succeed(options.getTunnel === undefined ? providerTunnel() : options.getTunnel),
    rotateTunnelKey: (_provider, tunnelId, clientPublicKey) =>
      Effect.sync(() => {
        calls?.rotateTunnelKey.push(clientPublicKey);
        return providerTunnel({ clientPublicKey });
      }),
    deleteTunnel: (_provider, tunnelId) =>
      Effect.sync(() => {
        calls?.deleteTunnel.push(tunnelId);
      }),
    attachTunnelNetwork: (_provider, _tunnelId, networkId) => {
      calls?.attachTunnelNetwork.push(networkId);
      return options.attachTunnelNetwork?.(networkId) ?? Effect.succeed({ networkId, addressV4: "10.50.0.2", addressV6: "fd50::2" });
    },
    detachTunnelNetwork: (_provider, _tunnelId, networkId) => {
      calls?.detachTunnelNetwork.push(networkId);
      return options.detachTunnelNetwork?.(networkId) ?? Effect.void;
    },
  };
}

type RepoCalls = {
  upserts: number;
  inserts: number;
  updates: number;
  lockAcquires: number;
  lockReleases: number;
  lockRenews: number;
  revoked: string[];
};

function testRepo(options: {
  calls?: RepoCalls;
  network?: CloudVmNetworkRow | null;
  tunnel?: CloudVmTunnelRow | null;
  lockAcquired?: boolean;
  lockRenewed?: boolean;
} = {}): VmRepositoryShape {
  const calls = options.calls;
  // Like the table: the live row for this device is the last one written, and
  // a revoked row is no longer found.
  let currentTunnel: CloudVmTunnelRow | null = options.tunnel ?? null;
  const base: Partial<VmRepositoryShape> = {
    findNetwork: () => Effect.succeed(options.network ?? null),
    upsertNetwork: (input) =>
      Effect.sync(() => {
        if (calls) calls.upserts += 1;
        return networkRow({
          userId: input.userId,
          providerNetworkId: input.providerNetworkId,
        });
      }),
    deleteNetwork: () => Effect.void,
    findAccessGrant: () => Effect.succeed(accessGrantRow()),
    findBlockingRevokedAccessGrant: () => Effect.succeed(null),
    listUserAccessGrants: () => Effect.succeed([accessGrantRow()]),
    upsertAccessGrant: () => Effect.succeed(accessGrantRow()),
    upsertAccessGrantSession: () => Effect.void,
    listAccessGrantSessionIds: () => Effect.succeed(["session-1"]),
    renameAccessGrant: () => Effect.succeed(accessGrantRow()),
    listAccessGrantTunnels: () => Effect.succeed(options.tunnel ? [options.tunnel] : []),
    claimAccessGrantMutation: () => Effect.succeed(true),
    releaseAccessGrantMutation: () => Effect.void,
    revokeAccessGrant: () => Effect.succeed({ revoked: true, stackSessionIds: ["session-1"] }),
    findTunnel: () => Effect.sync(() => currentTunnel),
    listUserTunnels: () => Effect.succeed(options.tunnel ? [options.tunnel] : []),
    insertTunnel: (input) =>
      Effect.sync(() => {
        if (calls) calls.inserts += 1;
        currentTunnel = tunnelRow({
          providerTunnelId: input.providerTunnelId,
          accessGrantId: input.accessGrantId,
          deviceFingerprint: input.deviceFingerprint,
          tunnelPurpose: input.tunnelPurpose,
          clientPublicKey: input.clientPublicKey,
        });
        return currentTunnel;
      }),
    updateTunnel: (input) =>
      Effect.sync(() => {
        if (calls) calls.updates += 1;
        currentTunnel = tunnelRow({
          ...(currentTunnel ? { id: currentTunnel.id } : {}),
          ...(input.clientPublicKey ? { clientPublicKey: input.clientPublicKey } : {}),
        });
        return currentTunnel;
      }),
    revokeTunnel: (id) =>
      Effect.sync(() => {
        calls?.revoked.push(id);
        if (currentTunnel?.id === id) currentTunnel = null;
        return true;
      }),
    acquireTunnelEnrollmentLock: () => Effect.sync(() => {
        if (calls) calls.lockAcquires += 1;
        return options.lockAcquired ?? true;
      }),
    releaseTunnelEnrollmentLock: () =>
      Effect.sync(() => {
        if (calls) calls.lockReleases += 1;
      }),
    renewTunnelEnrollmentLock: () =>
      Effect.sync(() => {
        if (calls) calls.lockRenews += 1;
        return options.lockRenewed ?? true;
      }),
  };
  return base as VmRepositoryShape;
}

function layerFor(repo: VmRepositoryShape, gateway: VmProviderGatewayShape) {
  return Layer.mergeAll(
    Layer.succeed(VmRepository, repo),
    Layer.succeed(VmProviderGateway, gateway),
  );
}

function newGatewayCalls(): GatewayCalls {
  return { ensureNetwork: 0, getNetwork: 0, getNetworkIds: [], createTunnel: [], rotateTunnelKey: [], deleteTunnel: [], attachTunnelNetwork: [], detachTunnelNetwork: [] };
}

function newRepoCalls(): RepoCalls {
  return {
    upserts: 0,
    inserts: 0,
    updates: 0,
    lockAcquires: 0,
    lockReleases: 0,
    lockRenews: 0,
    revoked: [],
  };
}

describe("WireGuard public key validation", () => {
  test("accepts a base64 32-byte key and rejects everything else", () => {
    expect(isWireGuardPublicKey(CLIENT_KEY)).toBe(true);
    // RFC 4648 Base64 allows digits in the final sextet. This is a real
    // CryptoKit-generated public key from the Nightly dogfood Mac.
    expect(isWireGuardPublicKey("/LP04D7GGKWfqnFrgW+y1f0UvH2OyvSccKvHGQnkR08=")).toBe(true);
    expect(isWireGuardPublicKey(`  ${CLIENT_KEY}  `)).toBe(true);
    expect(isWireGuardPublicKey("")).toBe(false);
    expect(isWireGuardPublicKey("not-a-key")).toBe(false);
    // 31 bytes: right shape class, wrong length.
    expect(isWireGuardPublicKey(Buffer.alloc(31, 1).toString("base64"))).toBe(false);
    // A private key would be the same shape; the regex can't tell, but a
    // URL/path can never pass.
    expect(isWireGuardPublicKey("https://example.com/AAAA")).toBe(false);
    expect(isWireGuardPublicKey(42)).toBe(false);
  });
});

describe("account slugs", () => {
  test("are stable, hashed, and do not embed the raw user id", () => {
    const slug = networkSlugForUser("user-abcdef");
    expect(slug).toBe(networkSlugForUser("user-abcdef"));
    expect(slug.startsWith("cmux-net-")).toBe(true);
    expect(slug).not.toContain("user-abcdef");
    const device = tunnelSlugForDevice("user-abcdef", "device-1");
    expect(device).toBe(tunnelSlugForDevice("user-abcdef", "device-1"));
    expect(device).not.toBe(tunnelSlugForDevice("user-abcdef", "device-2"));
    expect(device).not.toContain("user-abcdef");
    expect(networkSlugForTeam("same-id")).not.toBe(networkSlugForUser("same-id"));
    expect(vmClientRoutesTeamNetworks(new Request("https://cmux.test", {
      headers: { "x-cmux-private-network-routing": "other, team-networks" },
    }))).toBe(true);
  });
});

describe("team network CIDR pool", () => {
  test("returns every unique aligned /20 in the production pool", () => {
    const candidates = teamNetworkCidrCandidates("team-1");
    expect(candidates).toHaveLength(1024);
    expect(new Set(candidates).size).toBe(candidates.length);
    expect(candidates[0]).toBe(teamNetworkCidr("team-1"));
    const low = ipv4ToInt("10.128.0.0");
    const high = ipv4ToInt("10.191.255.255");
    for (const cidr of candidates) {
      const [address, prefix] = cidr.split("/");
      const base = ipv4ToInt(address!);
      expect(prefix).toBe("20");
      expect(base % 4096).toBe(0);
      expect(base).toBeGreaterThanOrEqual(low);
      expect(base + 4095).toBeLessThanOrEqual(high);
    }
  });
});

describe("resolveOwnerNetwork", () => {
  test("directory timeout aborts the lookup signal", async () => {
    let signal: AbortSignal | undefined;
    const result = await Effect.runPromise(listTeamMemberIdsWithTimeout({
      listMemberIds: async (_teamId, options) => {
        signal = options?.signal;
        return new Promise<readonly string[]>(() => {});
      },
    }, "team-1", 1));
    expect(result).toEqual({ error: "timeout" });
    expect(signal?.aborted).toBe(true);
  });

  test("provisions on first use and records the provider network", async () => {
    const gatewayCalls = newGatewayCalls();
    const repoCalls = newRepoCalls();
    const network = await Effect.runPromise(
      resolveOwnerNetwork({ userId: "user-1", provider: "freestyle" }).pipe(
        Effect.provide(layerFor(testRepo({ calls: repoCalls }), testGateway({ calls: gatewayCalls }))),
      ),
    );
    expect(network?.providerNetworkId).toBe(NETWORK.id);
    expect(gatewayCalls.ensureNetwork).toBe(1);
    expect(repoCalls.upserts).toBe(1);
  });

  test("reuses the recorded network without a provider read", async () => {
    const gatewayCalls = newGatewayCalls();
    const network = await Effect.runPromise(
      resolveOwnerNetwork({ userId: "user-1", provider: "freestyle" }).pipe(
        Effect.provide(layerFor(
          testRepo({ network: networkRow() }),
          testGateway({ calls: gatewayCalls }),
        )),
      ),
    );
    expect(network?.providerNetworkId).toBe(NETWORK.id);
    expect(gatewayCalls.ensureNetwork).toBe(0);
  });

  test("a resolve carrying the user's credential revalidates the recorded network", async () => {
    const gatewayCalls = newGatewayCalls();
    const repoCalls = newRepoCalls();
    await Effect.runPromise(
      resolveOwnerNetwork({
        userId: "user-1",
        provider: "freestyle",
        providerCredential: { provider: "gcp", accessToken: new SecretBytes(new TextEncoder().encode("t")), expiresAtUnix: Date.now() / 1000 + 300 },
      }).pipe(
        Effect.provide(layerFor(testRepo({ network: networkRow(), calls: repoCalls }), testGateway({ calls: gatewayCalls }))),
      ),
    );
    expect(gatewayCalls.ensureNetwork).toBe(1);
    expect(repoCalls.upserts).toBe(1);
  });

  test("keeps the recorded network id as the control-plane authority", async () => {
    const gatewayCalls = newGatewayCalls();
    const repoCalls = newRepoCalls();
    const recreated: ProviderNetwork = {
      ...NETWORK,
      id: "vpc-recreated-2",
      slug: networkSlugForUser("user-1"),
    };
    const network = await Effect.runPromise(
      resolveOwnerNetwork({ userId: "user-1", provider: "freestyle" }).pipe(
        Effect.provide(layerFor(
          testRepo({ calls: repoCalls, network: networkRow({ providerNetworkId: "vpc-deleted-1" }) }),
          testGateway({ calls: gatewayCalls, network: recreated }),
        )),
      ),
    );
    expect(network?.providerNetworkId).toBe("vpc-deleted-1");
    expect(gatewayCalls.ensureNetwork).toBe(0);
    expect(repoCalls.upserts).toBe(0);
  });

  test("directory errors and timeouts fall back to the personal network", async () => {
    const rejected = await Effect.runPromise(resolveOwnerNetwork({ userId: "user-1", provider: "freestyle", billingTeamId: "team-1", teamDirectory: { listMemberIds: async () => { throw new Error("directory"); } } }).pipe(Effect.provide(layerFor(testRepo(), testGateway()))));
    expect(rejected.scope).toBe("user");
    expect(rejected.memberIngress).toBe(false);
    const timedOut = await Effect.runPromise(resolveOwnerNetwork({ userId: "user-1", provider: "freestyle", billingTeamId: "team-1", directoryTimeoutMs: 1, teamDirectory: { listMemberIds: async () => new Promise<readonly string[]>(() => {}) } }).pipe(Effect.provide(layerFor(testRepo(), testGateway()))));
    expect(timedOut.scope).toBe("user");
    expect(timedOut.memberIngress).toBe(false);
  });

  test("nested provider failures have readable private-network diagnostics", () => {
    const upstream = Object.assign(new Error("upstream unavailable"), { status: 503, code: "UPSTREAM" });
    const providerError = new ProviderError("freestyle", "attachTunnelNetwork", upstream);
    const description = privateNetworkErrorDescription(new VmProviderOperationError({
      provider: "freestyle",
      operation: "attachTunnelNetwork",
      cause: providerError,
    }));
    expect(description).toContain("[freestyle] attachTunnelNetwork");
    expect(description).toContain("status=503 code=UPSTREAM upstream unavailable");
  });

  test("an existing team network is found by slug and reused by a current member of a one-member team", async () => {
    let directoryCalls = 0;
    const calls = newGatewayCalls();
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => { directoryCalls += 1; return ["user-1"]; } },
    }).pipe(Effect.provide(layerFor(testRepo({ network: networkRow() }), testGateway({ calls, teamNetworks: [TEAM_NETWORK] })))));
    expect(result).toMatchObject({ scope: "team", memberIngress: true, providerNetworkId: TEAM_NETWORK.id, cidr: TEAM_NETWORK.cidr, cidrV6: TEAM_NETWORK.cidrV6 });
    expect(directoryCalls).toBe(1);
    expect(calls.getNetworkIds).toEqual([networkSlugForTeam("team-1")]);
    expect(calls.ensureNetwork).toBe(0);
  });

  test("a removed member does not reuse an existing team network", async () => {
    const calls = newGatewayCalls();
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => ["user-2", "user-3"] },
    }).pipe(Effect.provide(layerFor(testRepo({ network: networkRow() }), testGateway({ calls, teamNetworks: [TEAM_NETWORK] })))));
    expect(result.scope).toBe("user");
    expect(result.memberIngress).toBe(false);
    expect(result.providerNetworkId).toBe(NETWORK.id);
    expect(calls.ensureNetwork).toBe(0);
  });

  test("a provider lookup failure does not fail a removed member's placement", async () => {
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => ["user-2", "user-3"] },
    }).pipe(Effect.provide(layerFor(testRepo({ network: networkRow() }), testGateway({ getNetworkFailure: (slug) => slug === networkSlugForTeam("team-1") })))));
    expect(result).toMatchObject({ scope: "user", providerNetworkId: NETWORK.id });
  });

  test("a removed member's fallback does not wait for a hung provider read", async () => {
    const gateway = testGateway();
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => ["user-2", "user-3"] },
    }).pipe(
      Effect.provide(layerFor(testRepo({ network: networkRow() }), { ...gateway, getNetwork: () => Effect.never })),
      Effect.timeout(1000),
    ));
    expect(result).toMatchObject({ scope: "user", providerNetworkId: NETWORK.id });
  });

  test("the team directory lookup and the provider read overlap instead of running in sequence", async () => {
    let providerReadStarted!: () => void;
    const providerRead = new Promise<void>((resolve) => { providerReadStarted = resolve; });
    const gateway = testGateway({ teamNetworks: [TEAM_NETWORK] });
    const getNetwork = gateway.getNetwork!;
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      directoryTimeoutMs: 1000,
      // Answers only once the provider read has begun: a sequential lookup
      // times out here and falls back to the personal network.
      teamDirectory: { listMemberIds: async () => { await providerRead; return ["user-1"]; } },
    }).pipe(Effect.provide(layerFor(testRepo({ network: networkRow() }), {
      ...gateway,
      getNetwork: (provider, slug) => Effect.sync(providerReadStarted).pipe(Effect.zipRight(getNetwork(provider, slug))),
    }))));
    expect(result).toMatchObject({ scope: "team", providerNetworkId: TEAM_NETWORK.id });
  });

  test("the personal network row is read alongside the team lookup", async () => {
    let rowReadStarted!: () => void;
    const rowRead = new Promise<void>((resolve) => { rowReadStarted = resolve; });
    const repo = testRepo({ network: networkRow() });
    const findNetwork = repo.findNetwork!;
    let directoryAnsweredInTime = false;
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      directoryTimeoutMs: 1000,
      // Answers only once the row read has begun; a sequential lookup times out.
      teamDirectory: {
        listMemberIds: async (_teamId, options) => {
          await rowRead;
          directoryAnsweredInTime = options?.signal?.aborted === false;
          return ["user-2"];
        },
      },
    }).pipe(Effect.provide(layerFor({
      ...repo,
      findNetwork: (userId, provider) => Effect.sync(rowReadStarted).pipe(Effect.zipRight(findNetwork(userId, provider))),
    }, testGateway()))));
    expect(result).toMatchObject({ scope: "user", providerNetworkId: NETWORK.id });
    expect(directoryAnsweredInTime).toBe(true);
  });

  test("directory failure with an existing team network falls back to the personal network", async () => {
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => { throw new Error("directory"); } },
    }).pipe(Effect.provide(layerFor(testRepo({ network: networkRow() }), testGateway({ teamNetworks: [TEAM_NETWORK] })))));
    expect(result.scope).toBe("user");
    expect(result.memberIngress).toBe(false);
    expect(result.providerNetworkId).toBe(NETWORK.id);
  });

  test("a one-member team with no team network stays on the personal network", async () => {
    const calls = newGatewayCalls();
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => ["user-1"] },
    }).pipe(Effect.provide(layerFor(testRepo({ network: networkRow() }), testGateway({ calls })))));
    expect(result).toMatchObject({ scope: "user", memberIngress: false, providerNetworkId: NETWORK.id });
    expect(calls.ensureNetwork).toBe(0);
  });

  test("a provider lookup failure fails the placement instead of creating a second team network", async () => {
    const calls = newGatewayCalls();
    const error = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => ["user-1", "user-2"] },
    }).pipe(
      Effect.provide(layerFor(testRepo({ network: networkRow() }), testGateway({ calls, getNetworkFailure: (slug) => slug === networkSlugForTeam("team-1") }))),
      Effect.flip,
    ));
    expect(error).toBeInstanceOf(VmProviderOperationError);
    expect(calls.ensureNetwork).toBe(0);
  });

  test("creates a new isolated team network for a capable multi-member team", async () => {
    let ensureOptions: { slug?: string; displayName?: string; cidr?: string; membersRule?: boolean } | undefined;
    let upserts = 0;
    const events: string[] = [];
    const repo = {
      ...testRepo({ network: networkRow() }),
      reserveTeamNetworkCidr: ({ candidates }: { candidates: readonly string[] }) => Effect.sync(() => {
        events.push("reserve");
        return candidates[0]!;
      }),
      upsertNetwork: () => Effect.sync(() => {
        upserts += 1;
        return networkRow();
      }),
    } as VmRepositoryShape;
    const gateway = {
      ...testGateway(),
      ensureNetwork: (_provider: string, options: { slug: string; displayName?: string; membersRule?: boolean }) => {
        events.push("ensure");
        ensureOptions = options;
        return Effect.succeed({ id: "vpc-created-team", slug: options.slug, cidr: TEAM_NETWORK.cidr, cidrV6: TEAM_NETWORK.cidrV6 });
      },
    } as VmProviderGatewayShape;
    const result = await Effect.runPromise(resolveOwnerNetwork({
      userId: "user-1",
      provider: "freestyle",
      billingTeamId: "team-1",
      teamDirectory: { listMemberIds: async () => ["user-1", "user-2"] },
    }).pipe(Effect.provide(layerFor(repo, gateway))));
    expect(ensureOptions).toEqual({
      slug: networkSlugForTeam("team-1"),
      displayName: networkSlugForTeam("team-1"),
      cidr: teamNetworkCidr("team-1"),
      membersRule: false,
    });
    expect(events).toEqual(["reserve", "ensure"]);
    expect(upserts).toBe(0);
    expect(result).toMatchObject({ scope: "team", memberIngress: true, providerNetworkId: "vpc-created-team", slug: networkSlugForTeam("team-1") });
  });

  test("fails closed when the provider has no private networking", async () => {
    const error = await Effect.runPromise(
      resolveOwnerNetwork({ userId: "user-1", provider: "freestyle" }).pipe(
        Effect.provide(layerFor(testRepo(), testGateway({ supports: false }))),
        Effect.flip,
      ),
    );
    expect(error).toBeInstanceOf(VmPrivateNetworkUnavailableError);
  });

  test("fails closed when the private-network kill switch is off", async () => {
    const prior = process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED;
    process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED = "0";
    try {
      const error = await Effect.runPromise(
        resolveOwnerNetwork({ userId: "user-1", provider: "freestyle" }).pipe(
          Effect.provide(layerFor(testRepo(), testGateway())),
          Effect.flip,
        ),
      );
      expect(error).toBeInstanceOf(VmPrivateNetworkUnavailableError);
    } finally {
      if (prior === undefined) delete process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED;
      else process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED = prior;
    }
  });
});

describe("enrollVmTunnel", () => {
  test("fails closed when another provider mutation owns the Mac", async () => {
    const gatewayCalls = newGatewayCalls();
    const repo = {
      ...testRepo({ network: networkRow() }),
      claimAccessGrantMutation: () => Effect.succeed(false),
    } as VmRepositoryShape;

    const error = await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "terminal",
        clientPublicKey: CLIENT_KEY,
      }).pipe(
        Effect.provide(layerFor(repo, testGateway({ calls: gatewayCalls }))),
        Effect.flip,
      ),
    );

    expect(error).toBeInstanceOf(VmAccessGrantMutationBusyError);
    expect(gatewayCalls.createTunnel).toHaveLength(0);
  });

  test("releases the Mac mutation lease when provider enrollment fails", async () => {
    const events: string[] = [];
    const repo = {
      ...testRepo({ network: networkRow() }),
      claimAccessGrantMutation: () => Effect.sync(() => {
        events.push("claim");
        return true;
      }),
      releaseAccessGrantMutation: () => Effect.sync(() => {
        events.push("release");
      }),
    } as VmRepositoryShape;
    const gateway = {
      ...testGateway(),
      createTunnel: () => Effect.sync(() => {
        events.push("provider-create");
        throw new VmProviderOperationError({
          provider: "freestyle",
          operation: "createTunnel",
          cause: new Error("provider unavailable"),
        });
      }),
    } as VmProviderGatewayShape;

    await expect(Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "terminal",
        clientPublicKey: CLIENT_KEY,
      }).pipe(Effect.provide(layerFor(repo, gateway))),
    )).rejects.toBeDefined();

    expect(events).toEqual(["claim", "provider-create", "release"]);
  });

  test("holds the physical Mac mutation lease through provider enrollment", async () => {
    const events: string[] = [];
    const repo = {
      ...testRepo(),
      claimAccessGrantMutation: () => Effect.sync(() => {
        events.push("claim");
        return true;
      }),
      releaseAccessGrantMutation: () => Effect.sync(() => {
        events.push("release");
      }),
    } as VmRepositoryShape;
    const gateway = {
      ...testGateway(),
      createTunnel: (_provider: string, options: CreateProviderTunnelOptions) =>
        Effect.sync(() => {
          events.push("provider-create");
          return { tunnel: providerTunnel({ clientPublicKey: options.clientPublicKey }), created: true, rotated: false };
        }),
    } as VmProviderGatewayShape;

    await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "terminal",
        stackSessionId: "session-1",
        sessionIssuedAt: new Date("2026-09-03T12:00:00Z"),
        clientPublicKey: CLIENT_KEY,
      }).pipe(Effect.provide(layerFor(repo, gateway))),
    );

    expect(events).toEqual(["claim", "provider-create", "release"]);
  });

  test("first enrollment creates a provider tunnel keyed to the device", async () => {
    const gatewayCalls = newGatewayCalls();
    const repoCalls = newRepoCalls();
    const issuedAt = new Date("2026-09-03T12:00:00Z");
    const recordedSessions: Array<{ stackSessionId: string; sessionIssuedAt: Date }> = [];
    const repo = {
      ...testRepo({ calls: repoCalls }),
      upsertAccessGrantSession: (input: { stackSessionId: string; sessionIssuedAt: Date }) =>
        Effect.sync(() => {
          recordedSessions.push({
            stackSessionId: input.stackSessionId,
            sessionIssuedAt: input.sessionIssuedAt,
          });
        }),
    } as VmRepositoryShape;
    const tunnel = await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "browser",
        deviceName: "Test Mac",
        stackSessionId: "session-stable",
        sessionIssuedAt: issuedAt,
        clientPublicKey: CLIENT_KEY,
      }).pipe(
        Effect.provide(layerFor(repo, testGateway({ calls: gatewayCalls }))),
      ),
    );
    expect(tunnel.created).toBe(true);
    expect(tunnel.rotated).toBe(false);
    expect(tunnel.clientPublicKey).toBe(CLIENT_KEY);
    expect(gatewayCalls.createTunnel).toHaveLength(1);
    expect(gatewayCalls.createTunnel[0]?.networkId).toBe(NETWORK.id);
    expect(repoCalls.inserts).toBe(1);
    expect(recordedSessions).toEqual([{
      stackSessionId: "session-stable",
      sessionIssuedAt: issuedAt,
    }]);
  });

  test("a login issued before physical Mac revoke cannot create its first tunnel later", async () => {
    const gatewayCalls = newGatewayCalls();
    const repo = {
      ...testRepo(),
      findBlockingRevokedAccessGrant: () => Effect.succeed(accessGrantRow({
        revokedAt: new Date("2026-09-03T13:00:00Z"),
      })),
    } as VmRepositoryShape;
    const error = await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "nightly-first-use",
        tunnelPurpose: "terminal",
        stackSessionId: "session-nightly-never-enrolled",
        sessionIssuedAt: new Date("2026-09-03T12:00:00Z"),
        clientPublicKey: CLIENT_KEY,
      }).pipe(
        Effect.provide(layerFor(repo, testGateway({ calls: gatewayCalls }))),
        Effect.flip,
      ),
    );
    expect(error).toBeInstanceOf(VmAccessGrantRevokedError);
    expect(gatewayCalls.createTunnel).toHaveLength(0);
  });

  test("re-enrolling with the same key is idempotent: no create, no rotate", async () => {
    const gatewayCalls = newGatewayCalls();
    const repoCalls = newRepoCalls();
    const tunnel = await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "browser",
        clientPublicKey: CLIENT_KEY,
      }).pipe(
        Effect.provide(layerFor(
          testRepo({ calls: repoCalls, network: networkRow(), tunnel: tunnelRow() }),
          testGateway({ calls: gatewayCalls }),
        )),
      ),
    );
    expect(tunnel.created).toBe(false);
    expect(tunnel.rotated).toBe(false);
    expect(gatewayCalls.createTunnel).toHaveLength(0);
    expect(gatewayCalls.rotateTunnelKey).toHaveLength(0);
    expect(repoCalls.updates).toBe(1); // config re-issue timestamp
  });

  test("a different key rotates the existing tunnel in place, keeping its address", async () => {
    const gatewayCalls = newGatewayCalls();
    const tunnel = await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "browser",
        clientPublicKey: OTHER_KEY,
      }).pipe(
        Effect.provide(layerFor(
          testRepo({ network: networkRow(), tunnel: tunnelRow() }),
          testGateway({ calls: gatewayCalls }),
        )),
      ),
    );
    expect(tunnel.rotated).toBe(true);
    expect(tunnel.created).toBe(false);
    expect(gatewayCalls.rotateTunnelKey).toEqual([OTHER_KEY]);
    expect(gatewayCalls.createTunnel).toHaveLength(0);
  });

  test("a control-plane row whose provider tunnel is gone re-enrolls fresh", async () => {
    const gatewayCalls = newGatewayCalls();
    const repoCalls = newRepoCalls();
    const tunnel = await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "browser",
        clientPublicKey: CLIENT_KEY,
      }).pipe(
        Effect.provide(layerFor(
          testRepo({ calls: repoCalls, network: networkRow(), tunnel: tunnelRow() }),
          testGateway({ calls: gatewayCalls, getTunnel: null }),
        )),
      ),
    );
    expect(tunnel.created).toBe(true);
    expect(repoCalls.revoked).toHaveLength(1);
    expect(gatewayCalls.createTunnel).toHaveLength(1);
  });

  test("fails typed when the provider has no private networking", async () => {
    const error = await Effect.runPromise(
      enrollVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceId: "mac-stable-1",
        deviceFingerprint: "device-1",
        tunnelPurpose: "browser",
        clientPublicKey: CLIENT_KEY,
      }).pipe(
        Effect.provide(layerFor(testRepo(), testGateway({ supports: false }))),
        Effect.flip,
      ),
    );
    expect(error).toBeInstanceOf(VmPrivateNetworkUnavailableError);
  });
});

describe("team tunnel reconciliation", () => {
  const TEAM_2: ProviderNetwork = { id: "vpc-team-2", slug: networkSlugForTeam("team-2"), cidr: "10.60.0.0/24", cidrV6: "fd60::/64" };

  function enroll(teamIds: readonly string[] | undefined, repo: VmRepositoryShape, gateway: VmProviderGatewayShape, teamIdsComplete = true) {
    return Effect.runPromise(enrollVmTunnel({
      userId: "user-1",
      provider: "freestyle",
      deviceId: "mac-stable-1",
      deviceFingerprint: "device-1",
      tunnelPurpose: "browser",
      clientPublicKey: CLIENT_KEY,
      ...(teamIds ? { teamIds, teamIdsComplete } : {}),
    }).pipe(Effect.provide(layerFor(repo, gateway))));
  }

  test("never returns a tunnel that a revoke deleted while team networks reconciled", async () => {
    // Reconciliation runs outside the lease, so a grant revoke can delete the
    // tunnel meanwhile. Returning its config would hand the client a dead peer.
    const repo = testRepo({ network: networkRow() });
    let revokeDuringAttach: (() => void) | null = null;
    const gateway = testGateway({
      teamNetworks: [TEAM_NETWORK],
      attachTunnelNetwork: (networkId) => Effect.sync(() => {
        revokeDuringAttach?.();
        return { networkId, addressV4: "10.50.0.2", addressV6: "fd50::2" };
      }),
    });
    revokeDuringAttach = () => {
      Effect.runSync(repo.findTunnel!({ userId: "user-1", deviceFingerprint: "device-1", tunnelPurpose: "browser" })
        .pipe(Effect.flatMap((row) => row ? repo.revokeTunnel!(row.id) : Effect.succeed(false))));
    };
    await expect(enroll(["team-1"], repo, gateway)).rejects.toThrow();
  });

  test("releases the Mac mutation lease before attaching team networks", async () => {
    // Every build and tunnel role on one Mac shares this lease. Holding it
    // across per-team provider calls answered them all 409 vm_access_grant_busy.
    const events: string[] = [];
    const repo = {
      ...testRepo({ network: networkRow() }),
      claimAccessGrantMutation: () => Effect.sync(() => {
        events.push("claim");
        return true;
      }),
      releaseAccessGrantMutation: () => Effect.sync(() => {
        events.push("release");
      }),
    } as VmRepositoryShape;
    const gateway = testGateway({
      teamNetworks: [TEAM_NETWORK],
      attachTunnelNetwork: (networkId) => Effect.sync(() => {
        events.push(`attach:${networkId}`);
        return { networkId, addressV4: "10.50.0.2", addressV6: "fd50::2" };
      }),
    });
    const result = await enroll(["team-1"], repo, gateway);
    expect(events).toEqual(["claim", "release", `attach:${TEAM_NETWORK.id}`]);
    expect(result.networks.map((network) => network.id)).toEqual([NETWORK.id, TEAM_NETWORK.id]);
  });

  test("a new tunnel is attached to the caller's team network and lists it after the home network", async () => {
    const calls = newGatewayCalls();
    const result = await enroll(["team-1"], testRepo({ network: networkRow() }), testGateway({ calls, teamNetworks: [TEAM_NETWORK] }));
    expect(calls.createTunnel).toHaveLength(1);
    expect(calls.attachTunnelNetwork).toEqual([TEAM_NETWORK.id]);
    expect(calls.detachTunnelNetwork).toEqual([]);
    expect(result.network.id).toBe(NETWORK.id);
    expect(result.networks).toEqual([
      { id: NETWORK.id, cidr: NETWORK.cidr, cidrV6: NETWORK.cidrV6, scope: "user" },
      { id: TEAM_NETWORK.id, cidr: TEAM_NETWORK.cidr, cidrV6: TEAM_NETWORK.cidrV6, scope: "team" },
    ]);
  });

  test("re-enrollment reuses the tunnel and only attaches the missing team network", async () => {
    const calls = newGatewayCalls();
    const live = providerTunnel({ attachments: [{ networkId: TEAM_NETWORK.id, addressV4: "10.50.0.2", addressV6: "fd50::2" }] });
    const result = await enroll(["team-1", "team-2"], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls, getTunnel: live, teamNetworks: [TEAM_NETWORK, TEAM_2] }));
    expect(calls.createTunnel).toHaveLength(0);
    expect(calls.rotateTunnelKey).toHaveLength(0);
    expect(calls.attachTunnelNetwork).toEqual([TEAM_2.id]);
    expect(result.networks.map((network) => network.id)).toEqual([NETWORK.id, TEAM_NETWORK.id, TEAM_2.id]);
  });

  test("the caller's personal team is not looked up as a team network", async () => {
    const calls = newGatewayCalls();
    await enroll(["user-1", "team-1"], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls, teamNetworks: [TEAM_NETWORK] }));
    expect(calls.getNetworkIds).toEqual([networkSlugForTeam("team-1")]);
  });

  test("a team without a provider network is skipped", async () => {
    const calls = newGatewayCalls();
    const result = await enroll(["team-1"], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls }));
    expect(calls.attachTunnelNetwork).toEqual([]);
    expect(result.networks).toHaveLength(1);
  });

  test("attachments to networks of teams the caller left are detached and the home network is kept", async () => {
    const calls = newGatewayCalls();
    const live = providerTunnel({ attachments: [
      { networkId: NETWORK.id, addressV4: "10.40.0.2", addressV6: "fd00:40::2" },
      { networkId: TEAM_NETWORK.id, addressV4: "10.50.0.2", addressV6: "fd50::2" },
      { networkId: TEAM_2.id, addressV4: "10.60.0.2", addressV6: "fd60::2" },
    ] });
    const result = await enroll(["team-1"], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls, getTunnel: live, teamNetworks: [TEAM_NETWORK, TEAM_2] }));
    expect(calls.attachTunnelNetwork).toEqual([]);
    expect(calls.detachTunnelNetwork).toEqual([TEAM_2.id]);
    expect(result.networks.map((network) => network.id)).toEqual([NETWORK.id, TEAM_NETWORK.id]);
  });

  test("a complete multi-team membership keeps every team network attached", async () => {
    const calls = newGatewayCalls();
    const live = providerTunnel({ attachments: [
      { networkId: NETWORK.id, addressV4: "10.40.0.2", addressV6: "fd00:40::2" },
      { networkId: TEAM_NETWORK.id, addressV4: "10.50.0.2", addressV6: "fd50::2" },
      { networkId: TEAM_2.id, addressV4: "10.60.0.2", addressV6: "fd60::2" },
    ] });
    const result = await enroll(["team-1", "team-2"], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls, getTunnel: live, teamNetworks: [TEAM_NETWORK, TEAM_2] }));
    expect(calls.attachTunnelNetwork).toEqual([]);
    expect(calls.detachTunnelNetwork).toEqual([]);
    expect(result.networks.map((network) => network.id)).toEqual([NETWORK.id, TEAM_NETWORK.id, TEAM_2.id]);
  });

  test("a partial team list (selected team only) attaches but never detaches other team networks", async () => {
    const calls = newGatewayCalls();
    const live = providerTunnel({ attachments: [
      { networkId: NETWORK.id, addressV4: "10.40.0.2", addressV6: "fd00:40::2" },
      { networkId: TEAM_2.id, addressV4: "10.60.0.2", addressV6: "fd60::2" },
    ] });
    const result = await enroll(["team-1"], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls, getTunnel: live, teamNetworks: [TEAM_NETWORK, TEAM_2] }), false);
    expect(calls.attachTunnelNetwork).toEqual([TEAM_NETWORK.id]);
    expect(calls.detachTunnelNetwork).toEqual([]);
    expect(result.networks.map((network) => network.id)).toEqual([NETWORK.id, TEAM_NETWORK.id]);
  });

  test("a team network lookup failure attaches the rest but keeps every existing attachment", async () => {
    const calls = newGatewayCalls();
    const live = providerTunnel({ attachments: [{ networkId: "vpc-team-gone", addressV4: "10.70.0.2", addressV6: null }] });
    const result = await enroll(["team-1", "team-2"], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({
      calls,
      getTunnel: live,
      teamNetworks: [TEAM_NETWORK, TEAM_2],
      getNetworkFailure: (slug) => slug === TEAM_NETWORK.slug,
    }));
    expect(calls.attachTunnelNetwork).toEqual([TEAM_2.id]);
    expect(calls.detachTunnelNetwork).toEqual([]);
    expect(result.networks.map((network) => network.id)).toEqual([NETWORK.id, TEAM_2.id]);
  });

  test("a failed stale detach does not fail enrollment", async () => {
    const calls = newGatewayCalls();
    const live = providerTunnel({ attachments: [{ networkId: TEAM_2.id, addressV4: "10.60.0.2", addressV6: null }] });
    const result = await enroll([], testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({
      calls,
      getTunnel: live,
      detachTunnelNetwork: () => Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "detachTunnelNetwork", cause: new Error("unavailable") })),
    }));
    expect(calls.detachTunnelNetwork).toEqual([TEAM_2.id]);
    expect(result.networks).toHaveLength(1);
  });

  test("a request without team ids leaves attachments alone", async () => {
    const calls = newGatewayCalls();
    const live = providerTunnel({ attachments: [{ networkId: TEAM_NETWORK.id, addressV4: "10.50.0.2", addressV6: null }] });
    const result = await enroll(undefined, testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls, getTunnel: live, teamNetworks: [TEAM_NETWORK] }));
    expect(calls.getNetwork).toBe(0);
    expect(calls.detachTunnelNetwork).toEqual([]);
    expect(result.networks).toHaveLength(1);
  });

  test("overlap and generic attach failures are skipped", async () => {
    const overlap = new VmProviderOperationError({ provider: "freestyle", operation: "attachTunnelNetwork", cause: new ProviderTunnelNetworkOverlapError("overlap") });
    const run = (error: VmProviderOperationError) => enroll(["team-1"], testRepo({ network: networkRow() }), testGateway({ teamNetworks: [TEAM_NETWORK], attachTunnelNetwork: () => Effect.fail(error) }));
    const overlapResult = await run(overlap);
    expect(overlapResult.networks).toHaveLength(1);
    const genericResult = await run(new VmProviderOperationError({ provider: "freestyle", operation: "attachTunnelNetwork", cause: new Error("unavailable") }));
    expect(genericResult.networks).toHaveLength(1);
  });

  test("read attaches the caller's team network", async () => {
    const calls = newGatewayCalls();
    const result = await Effect.runPromise(readVmTunnel({
      userId: "user-1",
      provider: "freestyle",
      deviceFingerprint: "device-1",
      tunnelPurpose: "browser",
      teamIds: ["team-1"],
    }).pipe(Effect.provide(layerFor(testRepo({ network: networkRow(), tunnel: tunnelRow() }), testGateway({ calls, teamNetworks: [TEAM_NETWORK] })))));
    expect(calls.attachTunnelNetwork).toEqual([TEAM_NETWORK.id]);
    expect(result.networks.map((network) => network.id)).toEqual([NETWORK.id, TEAM_NETWORK.id]);
  });
});

describe("readVmTunnel / revokeVmTunnel", () => {
  test("fails closed when rollback leaves only a stale network row", async () => {
    const prior = process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED;
    process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED = "0";
    try {
      const error = await Effect.runPromise(
        readVmTunnel({
          userId: "user-1",
          provider: "freestyle",
          deviceFingerprint: "device-1",
          tunnelPurpose: "terminal",
        }).pipe(
          Effect.provide(layerFor(
            testRepo({ network: networkRow(), tunnel: tunnelRow() }),
            testGateway({ network: { ...NETWORK, id: "vpc-recreated" } }),
          )),
          Effect.flip,
        ),
      );
      expect(error).toBeInstanceOf(VmPrivateNetworkUnavailableError);
    } finally {
      if (prior === undefined) delete process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED;
      else process.env.CMUX_VM_PRIVATE_NETWORK_ENABLED = prior;
    }
  });

  test("read fails typed for a device that never enrolled", async () => {
    const gatewayCalls = newGatewayCalls();
    const error = await Effect.runPromise(
      readVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceFingerprint: "device-unknown",
        tunnelPurpose: "browser",
      }).pipe(
        Effect.provide(layerFor(testRepo({ network: networkRow() }), testGateway({ calls: gatewayCalls }))),
        Effect.flip,
      ),
    );
    expect(error).toBeInstanceOf(VmTunnelNotFoundError);
    expect(gatewayCalls.getNetwork).toBe(0);
    expect(gatewayCalls.ensureNetwork).toBe(0);
  });

  test("reports a missing device as not found without a mutation lock", async () => {
    const error = await Effect.runPromise(
      readVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceFingerprint: "device-unknown",
        tunnelPurpose: "terminal",
      }).pipe(
        Effect.provide(layerFor(
          testRepo(),
          testGateway(),
        )),
        Effect.flip,
      ),
    );
    expect(error).toBeInstanceOf(VmTunnelNotFoundError);
  });

  test("revoke deletes the provider tunnel before marking the row revoked", async () => {
    const gatewayCalls = newGatewayCalls();
    const repoCalls = newRepoCalls();
    const result = await Effect.runPromise(
      revokeVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceFingerprint: "device-1",
        tunnelPurpose: "browser",
      }).pipe(
        Effect.provide(layerFor(
          testRepo({ calls: repoCalls, tunnel: tunnelRow() }),
          testGateway({ calls: gatewayCalls }),
        )),
      ),
    );
    expect(result.revoked).toBe(true);
    expect(gatewayCalls.deleteTunnel).toEqual(["tun-test-1"]);
    expect(repoCalls.revoked).toHaveLength(1);
    expect(repoCalls.lockAcquires).toBe(0);
    expect(repoCalls.lockReleases).toBe(0);
    expect(repoCalls.lockRenews).toBe(0);
  });

  test("revoking a device that never enrolled is a no-op, not an error", async () => {
    const result = await Effect.runPromise(
      revokeVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceFingerprint: "device-unknown",
        tunnelPurpose: "browser",
      }).pipe(Effect.provide(layerFor(testRepo(), testGateway()))),
    );
    expect(result.revoked).toBe(false);
  });

  test("serializes a missing-device read and releases the lease", async () => {
    const repoCalls = newRepoCalls();
    const error = await Effect.runPromise(
      readVmTunnel({
        userId: "user-1",
        provider: "freestyle",
        deviceFingerprint: "device-unknown",
        tunnelPurpose: "terminal",
      }).pipe(
        Effect.provide(layerFor(
          testRepo({ calls: repoCalls, network: networkRow() }),
          testGateway(),
        )),
        Effect.flip,
      ),
    );
    expect(error).toBeInstanceOf(VmTunnelNotFoundError);
    expect(repoCalls.lockAcquires).toBe(0);
    expect(repoCalls.lockReleases).toBe(0);
  });
});

describe("Cloud VM access grant revocation", () => {
  test("holds the physical Mac mutation lease through provider deletion", async () => {
    const events: string[] = [];
    const row = tunnelRow();
    const repo = {
      ...testRepo({ tunnel: row }),
      claimAccessGrantMutation: () => Effect.sync(() => {
        events.push("claim");
        return true;
      }),
      releaseAccessGrantMutation: () => Effect.sync(() => {
        events.push("release");
      }),
      revokeTunnel: () => Effect.sync(() => {
        events.push("row-revoke");
        return true;
      }),
      revokeAccessGrant: () => Effect.sync(() => {
        events.push("grant-revoke");
        return { revoked: true, stackSessionIds: [] };
      }),
    } as VmRepositoryShape;
    const gateway = {
      ...testGateway(),
      deleteTunnel: () => Effect.sync(() => {
        events.push("provider-delete");
      }),
    } as VmProviderGatewayShape;

    await Effect.runPromise(
      revokeVmAccessGrant({
        userId: "user-1",
        accessGrantId: accessGrantRow().id,
      }).pipe(Effect.provide(layerFor(repo, gateway))),
    );

    expect(events).toEqual([
      "claim",
      "provider-delete",
      "row-revoke",
      "grant-revoke",
      "release",
    ]);
  });

  test("revokes every tunnel role for one Mac", async () => {
    const deleted: string[] = [];
    const revoked: string[] = [];
    const rows = [
      tunnelRow({
        id: "00000000-0000-4000-8000-0000000000b1",
        providerTunnelId: "tun-userspace",
        tunnelPurpose: "terminal",
      }),
      tunnelRow({
        id: "00000000-0000-4000-8000-0000000000b2",
        providerTunnelId: "tun-vpn",
        tunnelPurpose: "browser",
      }),
    ];
    const repo = {
      ...testRepo(),
      findAccessGrant: () => Effect.succeed({
        id: "00000000-0000-4000-8000-0000000000c1",
        userId: "user-1",
        deviceId: "mac-stable-1",
        reportedName: "Lawrence’s MacBook Pro",
        displayName: null,
        modelIdentifier: "Mac15,6",
        osVersion: "26.0",
        architecture: "arm64",
        cmuxVersion: "0.65.0",
        cmuxBuild: "103",
        cmuxChannel: "nightly",
        createdAt: new Date(),
        updatedAt: new Date(),
        lastControlPlaneAt: new Date(),
        mutationLeaseId: null,
        mutationLeaseExpiresAt: null,
        revokedAt: null,
      }),
      listAccessGrantTunnels: () => Effect.succeed(rows),
      listAccessGrantSessionIds: () => Effect.succeed(["session-stable", "session-nightly"]),
      revokeTunnel: (id: string) => Effect.sync(() => {
        revoked.push(id);
        return true;
      }),
      revokeAccessGrant: () => Effect.succeed({ revoked: true, stackSessionIds: ["session-stable", "session-nightly"] }),
    } as VmRepositoryShape;
    const gateway = {
      ...testGateway(),
      deleteTunnel: (_provider: string, tunnelId: string) => Effect.sync(() => {
        deleted.push(tunnelId);
      }),
    } as VmProviderGatewayShape;

    const result = await Effect.runPromise(
      revokeVmAccessGrant({
        userId: "user-1",
        accessGrantId: "00000000-0000-4000-8000-0000000000c1",
      }).pipe(Effect.provide(layerFor(repo, gateway))),
    );

    expect(result.revoked).toBe(true);
    expect(result.stackSessionIds).toEqual(["session-stable", "session-nightly"]);
    expect(deleted).toEqual(["tun-userspace", "tun-vpn"]);
    expect(revoked).toEqual(rows.map((row) => row.id));
  });
});


describe("firewall rule not found (404 vm_firewall_rule_not_found)", () => {
  const rule = { id: "rule-1", action: "allow", source: { vpcId: NETWORK.id }, destination: { vpcId: NETWORK.id } };
  const gatewayWith = (deleted: string[], deleteFailure?: unknown) => ({
    ...testGateway(),
    listFirewallRules: () => Effect.succeed([rule]),
    getFirewallRule: (_provider: string, ruleId: string) =>
      ruleId === rule.id
        ? Effect.succeed(rule)
        : Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "getFirewallRule", cause: Object.assign(new Error("rule not found"), { status: 404 }) })),
    deleteFirewallRule: (_provider: string, ruleId: string) =>
      deleteFailure === undefined
        ? Effect.sync(() => void deleted.push(ruleId))
        : Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "deleteFirewallRule", cause: deleteFailure })),
  }) as unknown as VmProviderGatewayShape;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const tagOf = async (program: Effect.Effect<unknown, unknown, any>, gateway: VmProviderGatewayShape) => {
    const exit = await Effect.runPromiseExit(program.pipe(Effect.provide(layerFor(testRepo({ network: networkRow() }), gateway))) as Effect.Effect<unknown, unknown>);
    if (Exit.isSuccess(exit)) return null;
    const f = Cause.failureOption(exit.cause);
    return f._tag === "Some" ? ((f.value as { _tag?: string })._tag ?? "unknown") : "die";
  };

  test("deleting a rule that is not in the owner's network is VmFirewallRuleNotFoundError; nothing is deleted", async () => {
    const deleted: string[] = [];
    expect(await tagOf(deleteVmFirewallRule({ userId: "user-1", provider: "freestyle", ruleId: "rule-missing" }), gatewayWith(deleted))).toBe("VmFirewallRuleNotFoundError");
    expect(deleted).toEqual([]);
  });

  test("a rule deleted by someone else between the read and the delete (provider 404) is the same not-found", async () => {
    const deleted: string[] = [];
    expect(await tagOf(deleteVmFirewallRule({ userId: "user-1", provider: "freestyle", ruleId: "rule-1" }), gatewayWith(deleted, Object.assign(new Error("rule not found"), { status: 404 })))).toBe("VmFirewallRuleNotFoundError");
  });

  test("an existing rule is deleted; a missing rule read is the same not-found", async () => {
    const deleted: string[] = [];
    expect(await tagOf(deleteVmFirewallRule({ userId: "user-1", provider: "freestyle", ruleId: "rule-1" }), gatewayWith(deleted))).toBeNull();
    expect(deleted).toEqual(["rule-1"]);
    expect(await tagOf(getVmFirewallRule({ userId: "user-1", provider: "freestyle", ruleId: "rule-missing" }), gatewayWith([]))).toBe("VmFirewallRuleNotFoundError");
  });
});

describe("firewall VM endpoints on team-owned VMs", () => {
  // Staging rehearsal 2026-10-04: every new VM is team-owned (create requires a billing team), but the
  // firewall ownership check looked the VM up in the personal scope, so vmId endpoints were vm_not_found.
  const vmRow = (userId: string) => ({ id: "row-1", userId, ownerTeamId: "team-1", billingTeamId: "team-1", provider: "freestyle", providerVmId: "fs-1", status: "running" });
  const repoWith = (creator: string, scopes: Array<string | null | undefined>) => ({
    ...testRepo({ network: networkRow() }),
    findUserVm: (input: { billingTeamId?: string | null; providerVmId: string }) =>
      Effect.sync(() => { scopes.push(input.billingTeamId); return input.billingTeamId === "team-1" && input.providerVmId === "fs-1" ? vmRow(creator) : null; }),
    listUserVms: () => Effect.succeed([]),
  }) as unknown as VmRepositoryShape;
  const gateway = (created: unknown[]) => ({
    ...testGateway(),
    listFirewallRules: () => Effect.succeed([]),
    createFirewallRule: (_provider: string, rule: unknown) => Effect.sync(() => { created.push(rule); return { id: "rule-new", action: "allow" }; }),
  }) as unknown as VmProviderGatewayShape;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const run = async (program: Effect.Effect<unknown, unknown, any>, repo: VmRepositoryShape, gw: VmProviderGatewayShape) => {
    const exit = await Effect.runPromiseExit(program.pipe(Effect.provide(layerFor(repo, gw))) as Effect.Effect<unknown, unknown>);
    if (Exit.isSuccess(exit)) return null;
    const f = Cause.failureOption(exit.cause);
    return f._tag === "Some" ? ((f.value as { _tag?: string })._tag ?? "unknown") : "die";
  };
  const input = { userId: "user-1", provider: "freestyle" as const, billingTeamId: "team-1" };

  test("a rule from the caller's team-owned VM is created", async () => {
    const created: unknown[] = []; const scopes: Array<string | null | undefined> = [];
    expect(await run(createVmFirewallRule({ ...input, source: { cidr: "10.250.0.0/24" }, destination: { vmId: "fs-1", port: 8080, protocol: "tcp" } }), repoWith("user-1", scopes), gateway(created))).toBeNull();
    expect(scopes).toEqual(["team-1"]);
    // Only the rule reaches the provider (the Freestyle driver spreads it into the request body).
    expect(created).toEqual([{ source: { cidr: "10.250.0.0/24" }, destination: { vmId: "fs-1", port: 8080, protocol: "tcp" } }]);
  });

  test("rules of the caller's team-owned VM are listed", async () => {
    expect(await run(listVmFirewallRules({ ...input, vmId: "fs-1" }), repoWith("user-1", []), gateway([]))).toBeNull();
  });

  test("a teammate's VM is not on the caller's network: vm_not_found and nothing is created", async () => {
    const created: unknown[] = [];
    expect(await run(createVmFirewallRule({ ...input, source: { public: true }, destination: { vmId: "fs-1", port: 22, protocol: "tcp" } }), repoWith("user-2", []), gateway(created))).toBe("VmNotFoundError");
    expect(created).toEqual([]);
  });
});

describe("firewall rule ownership on the shared provider account", () => {
  // Staging rehearsal 2026-10-04: a rule from the caller's VM to a CIDR was created (201) but get and
  // delete answered 404, because they searched only the network listing, so the rule was orphaned.
  // The provider account is shared by every cmux user: a rule is the caller's only when its
  // destination names a caller resource and every resource it names is the caller's.
  const mine = { id: "fw-mine", action: "allow", source: { vmId: "fs-1" }, destination: { cidr: "10.250.0.0/24", port: 8080, protocol: "tcp" } };
  const intoMine = { id: "fw-into-mine", action: "allow", source: { public: true }, destination: { vmId: "fs-1", port: 443, protocol: "tcp" } };
  const foreign = { id: "fw-foreign", action: "allow", source: { public: true }, destination: { vmId: "fs-other", port: 22, protocol: "tcp" } };
  const base = { id: "fw-base", action: "allow", source: { vpcId: NETWORK.id }, destination: { vpcId: NETWORK.id } };
  type Rule = { id: string; action: string; source: Record<string, unknown>; destination: Record<string, unknown> };
  const all: Rule[] = [mine, intoMine, foreign, base];
  const vm = (providerVmId: string, userId = "user-1") => ({ id: `row-${providerVmId}`, userId, ownerTeamId: "team-1", billingTeamId: "team-1", provider: "freestyle", providerVmId, status: "running", createdAt: new Date(0) });
  const repo = () => ({
    ...testRepo({ network: networkRow() }),
    findUserVm: (input: { billingTeamId?: string | null; providerVmId: string }) => Effect.succeed(input.billingTeamId === "team-1" && input.providerVmId === "fs-1" ? vm("fs-1") : null),
    listUserVms: () => Effect.succeed([vm("fs-1"), vm("fs-teammate", "user-2")]),
  }) as unknown as VmRepositoryShape;
  type ListOptions = { vmId?: string; vpcId?: string; tunnelId?: string };
  const gateway = (log: { lists: ListOptions[]; created: unknown[]; deleted: string[] }) => ({
    ...testGateway(),
    listFirewallRules: (_p: string, options: ListOptions = {}) => Effect.sync(() => {
      log.lists.push(options);
      if (options.vmId) return all.filter((r) => r.source.vmId === options.vmId || r.destination.vmId === options.vmId || r === base);
      if (options.vpcId) return [base];
      return all;
    }),
    getFirewallRule: (_p: string, ruleId: string) => {
      const rule = all.find((r) => r.id === ruleId);
      return rule ? Effect.succeed(rule) : Effect.fail(new VmProviderOperationError({ provider: "freestyle", operation: "getFirewallRule", cause: Object.assign(new Error("rule not found"), { status: 404 }) }));
    },
    createFirewallRule: (_p: string, rule: unknown) => Effect.sync(() => { log.created.push(rule); return { id: "fw-new", action: "allow" }; }),
    deleteFirewallRule: (_p: string, ruleId: string) => Effect.sync(() => void log.deleted.push(ruleId)),
  }) as unknown as VmProviderGatewayShape;
  const newLog = () => ({ lists: [] as ListOptions[], created: [] as unknown[], deleted: [] as string[] });
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const run = async (program: Effect.Effect<unknown, unknown, any>, log = newLog()) => {
    const exit = await Effect.runPromiseExit(program.pipe(Effect.provide(layerFor(repo(), gateway(log)))) as Effect.Effect<unknown, unknown>);
    if (Exit.isSuccess(exit)) return { tag: null as string | null, value: exit.value, log };
    const f = Cause.failureOption(exit.cause);
    return { tag: f._tag === "Some" ? ((f.value as { _tag?: string })._tag ?? "unknown") : "die", value: undefined, log };
  };
  const input = { userId: "user-1", provider: "freestyle" as const, billingTeamId: "team-1" };

  test("a rule that names no caller resource as its destination is refused and not created", async () => {
    for (const rule of [
      { source: { cidr: "10.0.0.0/8" }, destination: { cidr: "10.0.0.0/8", port: 22, protocol: "tcp" as const } },
      { source: { public: true as const }, destination: { cidr: "10.0.0.0/8", port: 22, protocol: "tcp" as const } },
      { source: { vmId: "fs-1" }, destination: { public: true as const } },
    ]) {
      const result = await run(createVmFirewallRule({ ...input, ...rule }));
      expect([JSON.stringify(rule.destination), result.tag]).toEqual([JSON.stringify(rule.destination), "VmFirewallRuleInvalidError"]);
      expect(result.log.created).toEqual([]);
    }
  });

  test("get and delete find a rule that names the caller's VM but not the network", async () => {
    expect((await run(getVmFirewallRule({ ...input, ruleId: "fw-mine" }))).tag).toBeNull();
    const deleted = await run(deleteVmFirewallRule({ ...input, ruleId: "fw-mine" }));
    expect(deleted.tag).toBeNull();
    expect(deleted.log.deleted).toEqual(["fw-mine"]);
  });

  test("a rule with an endpoint field the API does not know is not the caller's", async () => {
    // Freestyle adds selectors as new optional fields; an unknown one could name another tenant.
    all.push({ id: "fw-unknown", action: "allow", source: { vmId: "fs-1" }, destination: { vmId: "fs-1", futureSelector: "foreign" } });
    try {
      expect((await run(getVmFirewallRule({ ...input, ruleId: "fw-unknown" }))).tag).toBe("VmFirewallRuleNotFoundError");
      const deleted = await run(deleteVmFirewallRule({ ...input, ruleId: "fw-unknown" }));
      expect(deleted.log.deleted).toEqual([]);
    } finally {
      all.pop();
    }
  });

  test("another tenant's rule is not found by get or delete, and nothing is deleted", async () => {
    expect((await run(getVmFirewallRule({ ...input, ruleId: "fw-foreign" }))).tag).toBe("VmFirewallRuleNotFoundError");
    const deleted = await run(deleteVmFirewallRule({ ...input, ruleId: "fw-foreign" }));
    expect(deleted.tag).toBe("VmFirewallRuleNotFoundError");
    expect(deleted.log.deleted).toEqual([]);
  });

  test("the list holds the caller's rules on the network and on the caller's own VMs only", async () => {
    const listed = await run(listVmFirewallRules(input));
    expect(listed.tag).toBeNull();
    expect((listed.value as Array<{ id: string }>).map((r) => r.id).sort()).toEqual(["fw-base", "fw-into-mine", "fw-mine"]);
    expect(listed.log.lists).not.toContainEqual({ vmId: "fs-teammate" });
  });

  test("a vmId filter lists that VM's rules without narrowing to the network", async () => {
    const listed = await run(listVmFirewallRules({ ...input, vmId: "fs-1" }));
    expect((listed.value as Array<{ id: string }>).map((r) => r.id).sort()).toEqual(["fw-base", "fw-into-mine", "fw-mine"]);
  });
});

describe("firewall limits on the shared provider account", () => {
  const vmRow = (n: number, status = "running") => ({ id: `row-${n}`, userId: "user-1", ownerTeamId: "team-1", billingTeamId: "team-1", provider: "freestyle", providerVmId: `fs-${n}`, status, createdAt: new Date(n * 1000) });
  const repoWith = (vms: ReturnType<typeof vmRow>[]) => ({
    ...testRepo({ network: networkRow() }),
    findUserVm: (input: { providerVmId: string }) => Effect.succeed(vms.find((vm) => vm.providerVmId === input.providerVmId) ?? null),
    listUserVms: () => Effect.succeed(vms),
  }) as unknown as VmRepositoryShape;
  const ownedRules = (count: number) => Array.from({ length: count }, (_, i) => ({ id: `fw-${i}`, action: "allow", source: { vpcId: NETWORK.id }, destination: { vpcId: NETWORK.id, port: 1000 + i, protocol: "tcp" } }));
  const gateway = (rules: unknown[], lists: unknown[], created: unknown[]) => ({
    ...testGateway(),
    listFirewallRules: (_p: string, options: unknown) => Effect.sync(() => { lists.push(options); return (options as { vpcId?: string }).vpcId ? rules : []; }),
    createFirewallRule: (_p: string, rule: unknown) => Effect.sync(() => { created.push(rule); return { id: "fw-new", action: "allow" }; }),
  }) as unknown as VmProviderGatewayShape;
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const tagOf = async (program: Effect.Effect<unknown, unknown, any>, repo: VmRepositoryShape, gw: VmProviderGatewayShape) => {
    const exit = await Effect.runPromiseExit(program.pipe(Effect.provide(layerFor(repo, gw))) as Effect.Effect<unknown, unknown>);
    if (Exit.isSuccess(exit)) return null;
    const f = Cause.failureOption(exit.cause);
    return f._tag === "Some" ? ((f.value as { _tag?: string })._tag ?? "unknown") : "die";
  };
  const input = { userId: "user-1", provider: "freestyle" as const, billingTeamId: "team-1" };
  const rule = { source: { public: true as const }, destination: { vpcId: NETWORK.id, port: 443, protocol: "tcp" as const } };

  test("a caller with 100 rules cannot create another (409 vm_firewall_rule_limit)", async () => {
    const created: unknown[] = [];
    expect(await tagOf(createVmFirewallRule({ ...input, ...rule }), repoWith([]), gateway(ownedRules(100), [], created))).toBe("VmFirewallRuleLimitError");
    expect(created).toEqual([]);
    expect(await tagOf(createVmFirewallRule({ ...input, ...rule }), repoWith([]), gateway(ownedRules(99), [], created))).toBeNull();
    expect(created).toHaveLength(1);
  });

  test("an unfiltered list reads at most 10 live VMs, newest first, besides the network", async () => {
    const vms = [...Array.from({ length: 25 }, (_, i) => vmRow(i)), vmRow(100, "failed"), vmRow(101, "destroyed")];
    const lists: Array<{ vmId?: string; vpcId?: string }> = [];
    expect(await tagOf(listVmFirewallRules(input), repoWith(vms), gateway([], lists, []))).toBeNull();
    expect(lists.filter((l) => l.vpcId)).toHaveLength(1);
    expect(lists.filter((l) => l.vmId).map((l) => l.vmId)).toEqual(Array.from({ length: 10 }, (_, i) => `fs-${24 - i}`));
  });
});
