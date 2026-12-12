/**
 * Fakes for the mesh experiment (cx-0op): the mesh tables in memory and the
 * provider's networking routes (private networks, tunnels, firewall rules, VM
 * networks) behind the real live mesh client. Every request is recorded in
 * the shared fake provider's call log, so "nothing reached upstream" checks
 * cover mesh calls too.
 */
import { Effect, Layer, Option, Redacted } from "effect";
import { inventoryOf, MeshStore, type MeshStoreService } from "../../src/db/mesh.ts";
import { makeMemoryMeshStore } from "../../src/db/mesh-memory.ts";
import { StoreError } from "../../src/db/sql.ts";
import { meshConfigLayer, type MeshBudgets } from "../../src/mesh/config.ts";
import { makeUpstreamMesh } from "../../src/upstream/live-mesh.ts";
import { UpstreamMesh } from "../../src/upstream/mesh.ts";
import type { FakeUpstream } from "./fake-upstream.ts";

const UPSTREAM_URL = "https://upstream.test";
const UPSTREAM_KEY = "upstream-test-key";

export interface FakeTunnel {
  readonly id: string;
  readonly clientPublicKey: string | null;
  readonly routes: ReadonlyArray<string>;
  readonly vpc: string;
  readonly ipv4: string;
  /** Changes on every key rotation, as the provider's does. */
  readonly serverPublicKey?: string;
  readonly slug?: string;
  readonly displayName?: string;
  /** The networks the provider reports the tunnel attached to; absent: the one it was created on (`vpc`). */
  readonly attachedVpcs?: ReadonlyArray<string>;
}

export interface FakeRule {
  readonly id: string;
  readonly source: Record<string, unknown>;
  readonly destination: Record<string, unknown>;
  readonly description: string | null;
}

export interface MeshFakeOptions {
  readonly experiment?: boolean;
  readonly tenants?: ReadonlyArray<string>;
  readonly services?: ReadonlyArray<string>;
  readonly budgets?: Partial<MeshBudgets>;
  /** RFD 0250: start and resume put a released mesh VM back on its network (CMUX_VM_ADDRESS_RELEASE). */
  readonly reattachAddresses?: boolean;
}

const json = (body: unknown, status = 200) => Response.json(body, { status });

export function makeMeshFakes(provider: FakeUpstream, options: MeshFakeOptions = {}) {
  const base = makeMemoryMeshStore();
  /** The next N rule records fail (the provider rule exists, its row does not). */
  let recordFailures = 0;
  /** The next N intent commits fail (the tunnel and its ownership rows exist, the device row does not). */
  let commitFailures = 0;
  /** The next N intent revocations by a device's delete fail. */
  let intentOfDeviceFailures = 0;
  /** The next N releases of a deleted device's commit fail. */
  let releaseCommitFailures = 0;
  /** While set, the next read of an intent's open attempts waits for this promise after it read them. */
  let attemptsReadHold: { readonly reached: () => void; readonly gate: Promise<void> } | null = null;
  /** While set, the next successful reconcile compare-and-set waits for this promise after it wrote. */
  let reconcileHold: { readonly reached: () => void; readonly gate: Promise<void> } | null = null;
  let inventoryRead: (() => void) | null = null;
  /** Set: the next successful intent commit tombstones its intent at once, and the ACL read after it fails. */
  let revokeAfterCommit = false;
  let failNextAcl = false;
  /** The per-tunnel endpoint names do not resolve. */
  let endpointDnsDown = false;
  /** The compile's one inventory read answers through the hooked reads above, so their injections still reach it. */
  const withInventory = (store: MeshStoreService): MeshStoreService => ({ ...store, meshInventory: inventoryOf(store) });
  const failingLayer = Layer.effect(
    MeshStore,
    Effect.map(MeshStore, (inner) => withInventory({
      ...inner,
      listDevices: (tenantId: Parameters<typeof inner.listDevices>[0], meshId: string) =>
        inner.listDevices(tenantId, meshId).pipe(Effect.tap(() => Effect.sync(() => { inventoryRead?.(); }))),
      listOpenAttempts: (...args: Parameters<typeof inner.listOpenAttempts>) =>
        inner.listOpenAttempts(...args).pipe(
          Effect.tap(() => {
            const hold = attemptsReadHold;
            if (hold === null) return Effect.void;
            attemptsReadHold = null;
            hold.reached();
            return Effect.promise(() => hold.gate);
          }),
        ),
      revokeIntentOfDevice: (...args: Parameters<typeof inner.revokeIntentOfDevice>) => {
        if (intentOfDeviceFailures > 0) {
          intentOfDeviceFailures -= 1;
          return Effect.fail(new StoreError({ operation: "intent.revokeOfDevice", cause: "injected" }));
        }
        return inner.revokeIntentOfDevice(...args);
      },
      releaseCommitOfDevice: (...args: Parameters<typeof inner.releaseCommitOfDevice>) => {
        if (releaseCommitFailures > 0) {
          releaseCommitFailures -= 1;
          return Effect.fail(new StoreError({ operation: "intent.releaseCommitOfDevice", cause: "injected" }));
        }
        return inner.releaseCommitOfDevice(...args);
      },
      beginReconcile: (...args: Parameters<typeof inner.beginReconcile>) =>
        inner.beginReconcile(...args).pipe(
          Effect.tap((ended) => {
            const hold = reconcileHold;
            if (hold === null || Option.isNone(ended)) return Effect.void;
            reconcileHold = null;
            hold.reached();
            return Effect.promise(() => hold.gate);
          }),
        ),
      commitDeviceIntent: (...args: Parameters<typeof inner.commitDeviceIntent>) => {
        if (commitFailures > 0) {
          commitFailures -= 1;
          return Effect.fail(new StoreError({ operation: "intent.commit", cause: "injected" }));
        }
        return inner.commitDeviceIntent(...args).pipe(
          Effect.tap((committed) => {
            if (!committed || !revokeAfterCommit) return Effect.void;
            revokeAfterCommit = false;
            failNextAcl = true;
            const [tenantId, , device, at] = args;
            return inner.revokeIntentOfDevice(tenantId, device.deviceId, at);
          }),
        );
      },
      currentAcl: (...args: Parameters<typeof inner.currentAcl>) => {
        if (failNextAcl) {
          failNextAcl = false;
          return Effect.fail(new StoreError({ operation: "mesh.currentAcl", cause: "injected" }));
        }
        return inner.currentAcl(...args);
      },
      recordRule: (tenantId: Parameters<typeof inner.recordRule>[0], rule: Parameters<typeof inner.recordRule>[1]) => {
        if (recordFailures > 0) {
          recordFailures -= 1;
          return Effect.fail(new StoreError({ operation: "mesh.recordRule", cause: "injected" }));
        }
        return inner.recordRule(tenantId, rule);
      },
      recordRules: (tenantId: Parameters<typeof inner.recordRules>[0], rules: Parameters<typeof inner.recordRules>[1]) => {
        if (recordFailures > 0 && rules.length > 0) {
          recordFailures -= 1;
          return Effect.fail(new StoreError({ operation: "mesh.recordRules", cause: "injected" }));
        }
        return inner.recordRules(tenantId, rules);
      },
    })),
  ).pipe(Layer.provide(base.layer));
  /** Every mesh store call waits this long first: a stand-in for one Worker-to-database round trip. */
  let storeLatencyMs = 0;
  /** Mesh store calls made so far: each is one round trip on the request's one database connection. */
  let storeCalls = 0;
  /** Calls per store method, and extra latency for one method (a stand-in for a slow apply's read). */
  const storeCallsOf = new Map<string, number>();
  const methodLatencyMs = new Map<string, number>();
  const latencyLayer = Layer.effect(
    MeshStore,
    Effect.map(MeshStore, (inner) => new Proxy(inner, {
      get(target, key, receiver) {
        const value: unknown = Reflect.get(target, key, receiver);
        if (typeof value !== "function") return value;
        return (...args: ReadonlyArray<unknown>) => {
          storeCalls += 1;
          if (typeof key === "string") storeCallsOf.set(key, (storeCallsOf.get(key) ?? 0) + 1);
          const run: unknown = Reflect.apply(value, target, args);
          const delayMs = storeLatencyMs + (typeof key === "string" ? methodLatencyMs.get(key) ?? 0 : 0);
          return delayMs > 0 && Effect.isEffect(run) ? Effect.zipRight(Effect.sleep(delayMs), run) : run;
        };
      },
    })),
  ).pipe(Layer.provide(failingLayer));
  const store = { ...base, layer: latencyLayer };
  const vpcs = new Map<string, { readonly id: string; readonly cidr: string; readonly slug?: string; readonly displayName?: string }>();
  let networkCreateStatus: number | null = null, networkLostReplies = 0, hideNetworks = false;
  let networkHold: Promise<void> | null = null, networkHeld = false;
  /** VM network attaches (PUT /v5/vms/{id}/networks): held until released, or failing the next N with a status. */
  let attachHold: Promise<void> | null = null, attachFailures: number[] = [];
  const attachWaiters: Array<() => void> = [];
  const networkWaiters: Array<() => void> = [];
  let tunnelHold: Promise<void> | null = null, tunnelHeld = false;
  let tunnelLandHold: Promise<void> | null = null, tunnelLostReplies = 0;
  const tunnelWaiters: Array<() => void> = [];
  const tunnels = new Map<string, FakeTunnel>();
  const rules = new Map<string, FakeRule>();
  /** VM provider id -> network id. */
  const vmNetworks = new Map<string, string>();
  const state: {
    mintKey: boolean;
    tunnelCreateStatus: number | null;
    tunnelDeleteStatus: number | null;
    ruleCreateStatus: number | null;
    ruleDeleteStatus: number | null;
    ruleCreates: number;
    rotations: number;
  } = {
    mintKey: false,
    tunnelCreateStatus: null,
    tunnelDeleteStatus: null,
    ruleCreateStatus: null,
    ruleDeleteStatus: null,
    ruleCreates: 0,
    rotations: 0,
  };
  let hostCounter = 10;
  // A VM created on a network (fake-upstream.ts's create) is on it exactly as one attached afterwards.
  provider.hooks.attachOnCreate = (vmId, vpc) => {
    const network = vpcs.get(vpc);
    if (network === undefined) return null;
    vmNetworks.set(vmId, vpc);
    return [{ vpc, vpcId: vpc, ipv4: `${network.cidr.split(".").slice(0, 3).join(".")}.${hostCounter++}` }];
  };
  /** While set, rule creates wait for this promise (a stalled provider call). */
  let ruleHold: Promise<void> | null = null;
  const heldWaiters: Array<() => void> = [];
  let heldCount = 0;

  const tunnelBody = (tunnel: FakeTunnel, privateKey: string) => ({
    id: tunnel.id,
    tunnelId: tunnel.id,
    endpointHost: `tun-${tunnel.id}.beta-vpn.example`,
    endpointPort: 51820,
    serverPublicKey: tunnel.serverPublicKey ?? "c2VydmVyLXB1YmxpYy1rZXktMzItYnl0ZXMtbG9uZyE=",
    clientPublicKey: tunnel.clientPublicKey ?? "bWludGVkLXB1YmxpYy1rZXktMzItYnl0ZXMtbG9uZyE=",
    clientAddressV4: "100.64.0.1/32",
    clientAddressV6: "fd00::1/128",
    routes: tunnel.routes,
    slug: tunnel.slug ?? null,
    displayName: tunnel.displayName ?? null,
    clientConfig: `[Interface]\nPrivateKey = ${privateKey}\nAddress = 100.64.0.1/32\n`,
    clientPrivateKey: privateKey,
    attachments: (tunnel.attachedVpcs ?? [tunnel.vpc]).map((vpcId) => ({ vpcId, address: tunnel.ipv4, ipv4: tunnel.ipv4, vpcCidr: "", allowedIps: [], createdAt: "2026-10-07T00:00:00Z" })),
    createdAt: "2026-10-07T00:00:00Z",
    updatedAt: "2026-10-07T00:00:00Z",
  });

  /** Answers the networking routes; null for anything else (the next fake answers it). */
  const upstream = async (request: Request): Promise<Response | null> => {
    const url = new URL(request.url);
    if (url.hostname === "cloudflare-dns.com") {
      // DNS over HTTPS for the per-tunnel endpoint names: they all resolve to one gateway.
      const host = url.searchParams.get("name") ?? "";
      return host.endsWith(".beta-vpn.example") && !endpointDnsDown ? json({ Status: 0, Answer: [{ name: host, type: 1, TTL: 60, data: "203.0.113.30" }] }) : json({ Status: 3 });
    }
    const path = url.pathname;
    const method = request.method;
    const isMesh =
      path === "/v5/vpcs" ||
      path.startsWith("/v5/vpcs/") ||
      path === "/v5/tunnels" ||
      path.startsWith("/v5/tunnels/") ||
      path === "/v5/firewall/rules" ||
      path.startsWith("/v5/firewall/rules/") ||
      /^\/v5\/vms\/[^/]+\/networks$/u.test(path);
    if (!isMesh) return null;
    // A VM's public egress (live-public-egress.ts) is fake-upstream.ts's: the list, a create sourced by one VM, and
    // a delete of a rule fake-upstream.ts holds.
    if (path === "/v5/firewall/rules" && method === "GET") return null;
    if (path.startsWith("/v5/firewall/rules/") && method === "DELETE" && !rules.has(decodeURIComponent(path.slice("/v5/firewall/rules/".length)))) return null;
    if (path === "/v5/firewall/rules" && method === "POST") {
      const peek: unknown = await request.clone().json().catch(() => null);
      const source: unknown = typeof peek === "object" && peek !== null ? Reflect.get(peek, "source") : undefined;
      const destination: unknown = typeof peek === "object" && peek !== null ? Reflect.get(peek, "destination") : undefined;
      if (typeof source === "object" && source !== null && "vmId" in source && typeof destination === "object" && destination !== null && "public" in destination) return null;
    }
    const raw = request.body === null ? null : new Uint8Array(await request.clone().arrayBuffer());
    const body: unknown = raw === null || raw.length === 0 ? null : JSON.parse(new TextDecoder().decode(raw));
    provider.calls.push({ method, path, search: url.searchParams, json: body, bytes: raw });
    if (request.headers.get("authorization") !== `Bearer ${UPSTREAM_KEY}`) return json({ message: "bad key" }, 401);
    const fields = typeof body === "object" && body !== null ? Object.fromEntries(Object.entries(body)) : {};

    if (path === "/v5/vpcs" && method === "POST") {
      if (networkHold !== null) {
        networkHeld = true;
        for (const wake of networkWaiters.splice(0)) wake();
        await networkHold;
      }
      if (networkCreateStatus !== null) return json({ message: "injected failure" }, networkCreateStatus);
      const id = `vpc-${crypto.randomUUID()}`;
      const cidr = typeof fields["cidr"] === "string" ? fields["cidr"] : "10.0.0.0/24";
      const slug = typeof fields["slug"] === "string" ? fields["slug"] : undefined;
      const displayName = typeof fields["displayName"] === "string" ? fields["displayName"] : undefined;
      if (slug !== undefined && [...vpcs.values()].some((vpc) => vpc.slug === slug)) return json({ message: "slug in use" }, 409);
      const vpc = { id, cidr, ...(slug === undefined ? {} : { slug }), ...(displayName === undefined ? {} : { displayName }) };
      vpcs.set(id, vpc);
      if (networkLostReplies > 0) { networkLostReplies--; throw new Error("lost network creation reply"); }
      return json({ ...vpc, cidrV6: "fd00:1::/64", createdAt: "2026-10-07T00:00:00Z" });
    }
    const vpcMatch = /^\/v5\/vpcs\/([^/]+)$/u.exec(path);
    if (vpcMatch !== null && method === "GET") {
      const id = decodeURIComponent(vpcMatch[1] ?? "");
      const found = hideNetworks ? undefined : vpcs.get(id) ?? [...vpcs.values()].find((vpc) => vpc.slug === id);
      return found === undefined ? json({ message: "not found" }, 404) : json({ ...found, cidrV6: "fd00:1::/64", createdAt: "2026-10-07T00:00:00Z" });
    }
    if (vpcMatch !== null && method === "DELETE") {
      const id = decodeURIComponent(vpcMatch[1] ?? "");
      if (!vpcs.has(id)) return json({ message: "not found" }, 404);
      if ([...vmNetworks.values()].includes(id) || [...tunnels.values()].some((tunnel) => tunnel.vpc === id)) return json({ message: "in use" }, 409);
      vpcs.delete(id);
      return new Response(null, { status: 204 });
    }
    if (path === "/v5/tunnels" && method === "POST") {
      if (state.tunnelCreateStatus !== null) return json({ message: "injected failure" }, state.tunnelCreateStatus);
      // A create held before it lands: the provider has not made the tunnel yet.
      if (tunnelLandHold !== null) {
        tunnelHeld = true;
        for (const wake of tunnelWaiters.splice(0)) wake();
        await tunnelLandHold;
      }
      const tunnelSlug = typeof fields["slug"] === "string" ? fields["slug"] : undefined;
      if (tunnelSlug !== undefined && [...tunnels.values()].some((tunnel) => tunnel.slug === tunnelSlug)) return json({ message: "slug in use" }, 409);
      const attach = Array.isArray(fields["vpcs"]) ? fields["vpcs"][0] : undefined;
      const vpc = typeof attach === "object" && attach !== null && "vpc" in attach && typeof attach.vpc === "string" ? attach.vpc : "";
      if (!vpcs.has(vpc)) return json({ message: "no such network" }, 404);
      const routesIn = Array.isArray(fields["routes"]) ? fields["routes"] : [];
      if (!routesIn.includes("fd00:1::/64")) return json({ code: "CONFLICT", message: "network IPv6 range outside the tunnel's routes" }, 409);
      const routes = Array.isArray(fields["routes"]) ? fields["routes"].filter((route): route is string => typeof route === "string") : [];
      const tunnel: FakeTunnel = {
        id: `tun-${crypto.randomUUID()}`,
        clientPublicKey: typeof fields["clientPublicKey"] === "string" ? fields["clientPublicKey"] : null,
        routes,
        vpc,
        ipv4: `10.128.0.${hostCounter++}`,
        ...(tunnelSlug === undefined ? {} : { slug: tunnelSlug }),
        ...(typeof fields["displayName"] === "string" ? { displayName: fields["displayName"] } : {}),
      };
      tunnels.set(tunnel.id, tunnel);
      // The tunnel exists, but its reply is lost (a timeout at the Worker).
      if (tunnelLostReplies > 0) {
        tunnelLostReplies -= 1;
        return json({ message: "gateway timeout" }, 504);
      }
      // A held create has made the tunnel but not answered yet: the enroll's commit comes late.
      if (tunnelHold !== null) {
        tunnelHeld = true;
        for (const wake of tunnelWaiters.splice(0)) wake();
        await tunnelHold;
      }
      // The provider mints a key when none is supplied; the test switch makes it mint one anyway.
      const minted = tunnel.clientPublicKey === null || state.mintKey ? "bWludGVkLXByaXZhdGUta2V5LTMyLWJ5dGVzLWxvbmch" : "";
      return json(tunnelBody(tunnel, minted));
    }
    if (path === "/v5/tunnels" && method === "GET") {
      return json({ tunnels: [...tunnels.values()].reverse().map((tunnel) => tunnelBody(tunnel, "")), totalCount: tunnels.size });
    }
    const rotateMatch = /^\/v5\/tunnels\/([^/]+)\/rotate-key$/u.exec(path);
    if (rotateMatch !== null && method === "POST") {
      const id = decodeURIComponent(rotateMatch[1] ?? "");
      const tunnel = tunnels.get(id);
      if (tunnel === undefined) return json({ message: "not found" }, 404);
      const clientPublicKey = typeof fields["clientPublicKey"] === "string" ? fields["clientPublicKey"] : null;
      state.rotations += 1;
      const rotated: FakeTunnel = { ...tunnel, clientPublicKey, serverPublicKey: btoa(`rotated-server-key-${String(state.rotations).padStart(13, "0")}`) };
      tunnels.set(id, rotated);
      const minted = clientPublicKey === null || state.mintKey ? "bWludGVkLXByaXZhdGUta2V5LTMyLWJ5dGVzLWxvbmch" : "";
      return json(tunnelBody(rotated, minted));
    }
    const tunnelMatch = /^\/v5\/tunnels\/([^/]+)$/u.exec(path);
    if (tunnelMatch !== null) {
      const idOrSlug = decodeURIComponent(tunnelMatch[1] ?? "");
      const tunnel = tunnels.get(idOrSlug) ?? [...tunnels.values()].find((candidate) => candidate.slug === idOrSlug);
      if (tunnel === undefined) return json({ message: "not found" }, 404);
      const id = tunnel.id;
      if (method === "GET") return json(tunnelBody(tunnel, ""));
      if (method === "DELETE") {
        if (state.tunnelDeleteStatus !== null) return json({ message: "injected failure" }, state.tunnelDeleteStatus);
        tunnels.delete(id);
        // Rules naming a deleted tunnel go with it.
        for (const [ruleId, rule] of rules) if (rule.source["tunnelId"] === id || rule.destination["tunnelId"] === id) rules.delete(ruleId);
        return new Response(null, { status: 204 });
      }
    }
    if (path === "/v5/firewall/rules" && method === "POST") {
      if (ruleHold !== null) {
        heldCount += 1;
        for (const wake of heldWaiters.splice(0)) wake();
        await ruleHold;
      }
      state.ruleCreates += 1;
      if (state.ruleCreateStatus !== null) return json({ message: "refused" }, state.ruleCreateStatus);
      const source = typeof fields["source"] === "object" && fields["source"] !== null ? Object.fromEntries(Object.entries(fields["source"])) : {};
      const destination =
        typeof fields["destination"] === "object" && fields["destination"] !== null ? Object.fromEntries(Object.entries(fields["destination"])) : {};
      const tunnelId = source["tunnelId"];
      const cidr = source["cidr"];
      const vmId = destination["vmId"];
      // A source is a tunnel or a cidr (the provider's matcher takes either).
      if (typeof cidr === "string") {
        if (tunnelId !== undefined || !/^[0-9a-f:]+\/128$/u.test(cidr)) return json({ message: "bad source" }, 400);
      } else if (typeof tunnelId !== "string" || !tunnels.has(tunnelId)) return json({ message: "no such tunnel" }, 404);
      if (typeof vmId !== "string" || !provider.vms.has(vmId)) return json({ message: "no such vm" }, 404);
      const rule: FakeRule = {
        id: `fwr-${crypto.randomUUID()}`,
        source,
        destination,
        description: typeof fields["description"] === "string" ? fields["description"] : null,
      };
      rules.set(rule.id, rule);
      return json({ ...rule, action: "allow", createdAt: "2026-10-07T00:00:00Z", updatedAt: "2026-10-07T00:00:00Z" });
    }
    const ruleMatch = /^\/v5\/firewall\/rules\/([^/]+)$/u.exec(path);
    if (ruleMatch !== null && method === "DELETE") {
      const id = decodeURIComponent(ruleMatch[1] ?? "");
      if (state.ruleDeleteStatus !== null) return json({ message: "injected failure" }, state.ruleDeleteStatus);
      if (!rules.delete(id)) return json({ message: "not found" }, 404);
      return new Response(null, { status: 204 });
    }
    const networksMatch = /^\/v5\/vms\/([^/]+)\/networks$/u.exec(path);
    if (networksMatch !== null && method === "PUT") {
      const vmId = decodeURIComponent(networksMatch[1] ?? "");
      if (attachHold !== null) {
        for (const wake of attachWaiters.splice(0)) wake();
        await attachHold;
      }
      const failure = attachFailures.shift();
      if (failure !== undefined) return json({ message: "injected failure" }, failure);
      if (!provider.vms.has(vmId)) return json({ message: "no such vm" }, 404);
      const list = Array.isArray(fields["networks"]) ? fields["networks"] : [];
      const first = list[0];
      if (first === undefined) {
        vmNetworks.delete(vmId);
        const vm = provider.vms.get(vmId); if (vm !== undefined) vm.vpcs = [];
        return json({ id: vmId, vpcs: [] });
      }
      const vpc = typeof first === "object" && first !== null && "vpc" in first && typeof first.vpc === "string" ? first.vpc : "";
      if (!vpcs.has(vpc)) return json({ message: "no such network" }, 404);
      vmNetworks.set(vmId, vpc);
      const block = vpcs.get(vpc)!.cidr.split(".").slice(0, 3).join(".");
      // An explicit address (RFD 0250 re-attach) is honored when free; one another VM holds answers 409, as the provider does.
      const requested = typeof first === "object" && first !== null && "ipv4" in first && typeof first.ipv4 === "string" ? first.ipv4 : null;
      if (requested !== null && [...provider.vms.entries()].some(([id, other]) => id !== vmId && (other.vpcs ?? []).some((a) => a.vpc === vpc && a.ipv4 === requested))) {
        return json({ message: "address in use" }, 409);
      }
      const attachments = [{ vpc, vpcId: vpc, ipv4: requested ?? `${block}.${hostCounter++}` }];
      const vm = provider.vms.get(vmId); if (vm !== undefined) vm.vpcs = attachments;
      return json({ id: vmId, vpcs: attachments });
    }
    return json({ message: "no route" }, 404);
  };

  let client: ReturnType<typeof makeUpstreamMesh> | null = null;
  let providerFetch: ((request: Request) => Promise<Response>) | null = null;
  const layer = (fetch: (request: Request) => Promise<Response>) => {
    providerFetch = fetch;
    client = makeUpstreamMesh({ baseUrl: UPSTREAM_URL, apiKey: Redacted.make(UPSTREAM_KEY), environment: "local", fetch });
    return (
    Layer.mergeAll(
      store.layer,
      Layer.succeed(UpstreamMesh, client),
      meshConfigLayer({
        experiment: options.experiment ?? true,
        tenantIds: options.tenants ?? ["team_alpha", "team_bravo"],
        ...(options.services === undefined ? {} : { serviceIds: options.services }),
        ...(options.budgets === undefined ? {} : { budgets: options.budgets }),
        ...(options.reattachAddresses === undefined ? {} : { reattachAddresses: options.reattachAddresses }),
      }),
    ));
  };

  return {
    upstream,
    layer,
    store,
    onDeviceInventoryRead(hook: () => void) { inventoryRead = hook; },
    /** Delays every mesh store call by `ms` (0: none), so a test can count serial database round trips. */
    delayStoreCalls(ms: number) { storeLatencyMs = ms; },
    /** How many mesh store calls have been made (each is a database round trip in production). */
    storeCallCount() { return storeCalls; },
    /** How many calls of store method `method` have been made. */
    storeCallCountOf(method: string) { return storeCallsOf.get(method) ?? 0; },
    /** Delays every call of store method `method` by `ms` more (0: none). */
    delayStoreMethod(method: string, ms: number) { methodLatencyMs.set(method, ms); },
    failNetworkCreates(status: number | null) { networkCreateStatus = status; },
    loseNetworkReplies(times: number) { networkLostReplies = times; },
    hideNetworks(on: boolean) { hideNetworks = on; },
    holdNetworkCreates(): () => void {
      let release = () => {};
      networkHeld = false;
      networkHold = new Promise<void>((resolve) => { release = () => { networkHold = null; resolve(); }; });
      return () => release();
    },
    /** Tunnel creates make the tunnel, then stall their reply until the returned function is called. */
    holdTunnelCreates(): () => void {
      let release = () => {};
      tunnelHeld = false;
      tunnelHold = new Promise<void>((resolve) => { release = () => { tunnelHold = null; resolve(); }; });
      return () => release();
    },
    /** Tunnel creates stall before the provider makes the tunnel, until the returned function is called. */
    holdTunnelLanding(): () => void {
      let release = () => {};
      tunnelHeld = false;
      tunnelLandHold = new Promise<void>((resolve) => { release = () => { tunnelLandHold = null; resolve(); }; });
      return () => release();
    },
    /** The next `times` tunnel creates make the tunnel and then answer 504, as a lost reply. */
    loseTunnelReplies(times: number) { tunnelLostReplies = times; },
    /** Resolves once a tunnel create is stalled by holdTunnelCreates (the tunnel exists) or holdTunnelLanding (it does not yet). */
    tunnelCreateHeld(): Promise<void> {
      return tunnelHeld ? Promise.resolve() : new Promise<void>((resolve) => tunnelWaiters.push(resolve));
    },
    /** VM network attaches stall until the returned `release`; `reached` resolves once one is stalled. */
    holdVmAttaches(): { readonly reached: Promise<void>; readonly release: () => void } {
      let release = () => {};
      const reached = new Promise<void>((resolve) => attachWaiters.push(resolve));
      attachHold = new Promise<void>((resolve) => { release = () => { attachHold = null; resolve(); }; });
      return { reached, release: () => release() };
    },
    /** The next `times` VM network attaches answer `status`. */
    failVmAttaches(status: number, times = 1) { for (let i = 0; i < times; i += 1) attachFailures.push(status); },
    networkCreateHeld(): Promise<void> {
      return networkHeld ? Promise.resolve() : new Promise<void>((resolve) => networkWaiters.push(resolve));
    },
    setProviderConfig(baseUrl = UPSTREAM_URL, apiKey = UPSTREAM_KEY) {
      if (client === null || providerFetch === null) throw new Error("mesh client has not been composed");
      Object.assign(client, makeUpstreamMesh({ baseUrl, apiKey: Redacted.make(apiKey), environment: "local", fetch: providerFetch }));
    },
    /** The next read of an intent's open attempts stalls after reading, until `release`; `reached` resolves when it does. */
    holdNextOpenAttemptsRead(): { readonly reached: Promise<void>; readonly release: () => void } {
      let release = () => {};
      let reachedResolve = () => {};
      const reached = new Promise<void>((resolve) => { reachedResolve = resolve; });
      const gate = new Promise<void>((resolve) => { release = resolve; });
      attemptsReadHold = { reached: () => reachedResolve(), gate };
      return { reached, release };
    },
    /** The next successful reconcile compare-and-set stalls after it wrote, until `release`; `reached` resolves then. */
    holdNextReconcile(): { readonly reached: Promise<void>; readonly release: () => void } {
      let release = () => {};
      let reachedResolve = () => {};
      const reached = new Promise<void>((resolve) => { reachedResolve = resolve; });
      const gate = new Promise<void>((resolve) => { release = resolve; });
      reconcileHold = { reached: () => reachedResolve(), gate };
      return { reached, release };
    },
    /** The next `times` intent revocations by a device's delete fail. */
    failIntentOfDeviceRevokes(times: number) {
      intentOfDeviceFailures = times;
    },
    /** The next intent commit is tombstoned right after it lands (a revoke between commit and ACL), and its ACL apply fails. */
    revokeAndFailAclAfterNextCommit() {
      revokeAfterCommit = true;
    },
    /** The tunnel endpoint names stop (or start again) resolving. */
    failEndpointDns(on: boolean) {
      endpointDnsDown = on;
    },
    /** The next `times` releases of a deleted device's commit fail. */
    failReleaseCommits(times: number) {
      releaseCommitFailures = times;
    },
    /** The next `times` intent commits fail after the provider created the tunnel. */
    failIntentCommits(times: number) {
      commitFailures = times;
    },
    /** The next `times` rule records fail after the provider created the rule. */
    failRuleRecords(times: number) {
      recordFailures = times;
    },
    vpcs,
    tunnels,
    rules,
    vmNetworks,
    /** The provider mints a private key on the next tunnel creates, even with a client key. */
    mintKeys(on: boolean) {
      state.mintKey = on;
    },
    /** Tunnel creates answer `status` (null: normal). */
    failTunnelCreates(status: number | null) {
      state.tunnelCreateStatus = status;
    },
    /** Tunnel deletes answer `status` (null: normal). */
    failTunnelDeletes(status: number | null) {
      state.tunnelDeleteStatus = status;
    },
    /** Rule creates answer `status` (null: normal). */
    /** Rule deletes answer `status` (null: normal). */
    failRuleDeletes(status: number | null) {
      state.ruleDeleteStatus = status;
    },
    failRuleCreates(status: number | null) {
      state.ruleCreateStatus = status;
    },
    ruleCreateCount: () => state.ruleCreates,
    /** Rule creates stall until the returned function is called. */
    holdRuleCreates(): () => void {
      let release = () => {};
      ruleHold = new Promise<void>((resolve) => {
        release = () => {
          ruleHold = null;
          resolve();
        };
      });
      heldCount = 0;
      return () => release();
    },
    /** Resolves once a rule create is stalled by holdRuleCreates. */
    ruleCreateHeld(): Promise<void> {
      if (heldCount > 0) return Promise.resolve();
      return new Promise<void>((resolve) => heldWaiters.push(resolve));
    },
  };
}

export type MeshFakes = ReturnType<typeof makeMeshFakes>;
