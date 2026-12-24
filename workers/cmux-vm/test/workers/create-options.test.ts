/**
 * Create options from the cmux Actions design (N2, N3, N4, N8, N10, N13):
 * sizes (base image plus grow, not atomic), run and auto-delete limits,
 * labels and the label filter, exec user and stdin, file mode, quota overrides.
 */
import { Effect, Layer } from "effect";
import { afterEach, describe, expect, it } from "vitest";
import { requestFingerprint } from "../../src/handlers/idempotency.ts";
import { memoryLimitsLayer, TenantLimits } from "../../src/limits/service.ts";
import { bearer } from "../support/endpoints.ts";
import { makeHarness } from "../support/harness.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;

const TENANT_A = "team_alpha";

let h: Harness | undefined;
const harness = async (options: Parameters<typeof makeHarness>[0] = {}) => {
  h = await makeHarness(options);
  return h;
};
afterEach(async () => {
  await h?.dispose();
  h = undefined;
});

const json = async (response: Response): Promise<Record<string, unknown>> => {
  const body: unknown = await response.json();
  return typeof body === "object" && body !== null ? Object.fromEntries(Object.entries(body)) : {};
};

const create = (t: Harness, key: string, body: unknown, headers: Record<string, string> = {}) => t.request("/v1/vms", { ...bearer(key), ...headers }, { method: "POST", body });

describe("resources", () => {
  it("boots the largest base size inside the request, then grows to it", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:write"]);

    const response = await create(t, key, { resources: { vcpus: 12, memoryMib: 24576 } });

    expect(response.status).toBe(201);
    expect(await json(response)).toMatchObject({ resources: { vcpus: 12, memoryMib: 24576, diskMib: 65536 } });
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).toMatchObject({ snapshotId: "freestyle/ubuntu-lg" });
    expect(t.upstream.callsTo("POST", /\/resize$/).map((call) => call.json)).toEqual([{ cpu: 12, memory: 24576 }]);
  });

  it("does not resize when a base size matches exactly", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:write"]);

    const response = await create(t, key, { resources: { vcpus: 2, memoryMib: 4096, diskMib: 16384 } });

    expect(response.status).toBe(201);
    expect(t.upstream.callsTo("POST", /\/resize$/)).toHaveLength(0);
  });

  it("retains the allocation and returns its recovery handle when growing fails", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:write"]);
    t.upstream.fail("resize", 409);

    const response = await create(t, key, { resources: { diskMib: 50000 } });

    expect(response.status).toBe(503);
    const { creationKey } = await response.json<{ creationKey: string }>();
    expect(creationKey).toMatch(/^vcr_[0-9a-hjkmnp-tv-z]{26}$/);
    expect(t.upstream.vms.size).toBe(1);
    const retry = await create(t, key, { resources: { diskMib: 50000 } }, { "idempotency-key": creationKey });
    expect(retry.status).toBe(201);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
    expect(t.upstream.vms.size).toBe(1);
    expect(t.resources.filter((row) => row.kind === "vm")).toHaveLength(1);
  });

  it("rejects sizes outside the allowed range", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:write"]);
    expect((await create(t, key, { resources: { vcpus: 1 } })).status).toBe(400);
    expect((await create(t, key, { resources: { memoryMib: 1_000_000 } })).status).toBe(400);
    expect(t.upstreamRequests).toHaveLength(0);
  });
});

describe("run and auto-delete limits", () => {
  it("passes maxRunSeconds and autoDeleteSeconds to the VM", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:write"]);

    expect((await create(t, key, { maxRunSeconds: 3600, autoDeleteSeconds: 86400 })).status).toBe(201);

    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).toMatchObject({ maxRunSeconds: 3600, autoDeleteSeconds: 86400 });
  });
});

describe("deadline (ttlSeconds)", () => {
  /** Limits whose idempotency claims record the fingerprint each create or fork sent. */
  const recordingLimits = async () => {
    const inner = await Effect.runPromise(Effect.provide(TenantLimits, memoryLimitsLayer()));
    const fingerprints: string[] = [];
    const layer = Layer.succeed(TenantLimits, {
      ...inner,
      begin: (tenantId, key, fingerprint, clientFingerprint, generated, holder) => {
        fingerprints.push(fingerprint);
        return inner.begin(tenantId, key, fingerprint, clientFingerprint, generated, holder);
      },
    });
    return { layer, fingerprints };
  };
  const fingerprintOf = (request: unknown) => Effect.runPromise(requestFingerprint(request));

  it("forwards ttlSeconds to the provider and shows it on the VM", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:read", "vm:write"]);

    const response = await create(t, key, { ttlSeconds: 3600 });

    expect(response.status).toBe(201);
    const vm = await json(response);
    expect(vm).toMatchObject({ ttlSeconds: 3600 });
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).toMatchObject({ ttlSeconds: 3600 });
    expect(await json(await t.request(`/v1/vms/${String(vm.id)}`, bearer(key)))).toMatchObject({ ttlSeconds: 3600 });
  });

  it("sends nothing when omitted and keeps the create fingerprint of a request from before the field", async () => {
    const limits = await recordingLimits();
    const t = await harness({ limits: limits.layer });
    const key = await t.addKey(TENANT_A, ["vm:write"]);

    const response = await create(t, key, { displayName: "plain" }, { "idempotency-key": "ttl-omitted" });

    expect(response.status).toBe(201);
    expect(await json(response)).toMatchObject({ ttlSeconds: null });
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).not.toHaveProperty("ttlSeconds");
    expect(limits.fingerprints).toEqual([await fingerprintOf(["createVm", "plain", null, null, null, null, null, null])]);
  });

  it("puts the deadline in the fingerprint only when given, so a key cannot be replayed with another deadline", async () => {
    const limits = await recordingLimits();
    const t = await harness({ limits: limits.layer });
    const key = await t.addKey(TENANT_A, ["vm:write"]);
    const headers = { "idempotency-key": "ttl-given" };

    expect((await create(t, key, { displayName: "bounded", ttlSeconds: 600 }, headers)).status).toBe(201);
    expect(limits.fingerprints[0]).toBe(await fingerprintOf(["createVm", "bounded", null, null, null, null, null, null, "ttl:600"]));
    expect((await create(t, key, { displayName: "bounded", ttlSeconds: 900 }, headers)).status).toBe(409);
    expect((await create(t, key, { displayName: "bounded" }, headers)).status).toBe(409);
    expect((await create(t, key, { displayName: "bounded", ttlSeconds: 600 }, headers)).status).toBe(201);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)).toHaveLength(1);
  });

  it("forwards ttlSeconds on fork and keeps the fork fingerprint when omitted", async () => {
    const limits = await recordingLimits();
    const t = await harness({ limits: limits.layer });
    const key = await t.addKey(TENANT_A, ["vm:write"]);
    const source = t.addVm(TENANT_A, "running");
    const fork = (body: unknown, idempotencyKey: string) =>
      t.request(`/v1/vms/${source.vmId}/fork`, { ...bearer(key), "idempotency-key": idempotencyKey }, { method: "POST", body });

    const bounded = await fork({ ttlSeconds: 7200 }, "fork-ttl");
    expect(bounded.status).toBe(201);
    expect(await json(bounded)).toMatchObject({ ttlSeconds: 7200 });
    const plain = await fork({}, "fork-plain");
    expect(plain.status).toBe(201);
    expect(await json(plain)).toMatchObject({ ttlSeconds: null });

    const sent = t.upstream.callsTo("POST", /^\/v5\/vms$/).map((call) => call.json);
    expect(sent[0]).toMatchObject({ ttlSeconds: 7200 });
    expect(sent[1]).not.toHaveProperty("ttlSeconds");
    expect(limits.fingerprints).toEqual([
      await fingerprintOf(["forkVm", source.vmId, null, null, null, null, null, "ttl:7200"]),
      await fingerprintOf(["forkVm", source.vmId, null, null, null, null, null]),
    ]);
  });

  it("rejects a deadline outside -1 to 365 days, on create and fork", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:write"]);
    const source = t.addVm(TENANT_A, "running");
    for (const ttlSeconds of [-2, 365 * 24 * 60 * 60 + 1, 1.5, "60"]) {
      expect((await create(t, key, { ttlSeconds })).status).toBe(400);
      expect((await t.request(`/v1/vms/${source.vmId}/fork`, bearer(key), { method: "POST", body: { ttlSeconds } })).status).toBe(400);
    }
    expect(t.upstreamRequests).toHaveLength(0);
    expect((await create(t, key, { ttlSeconds: -1 })).status).toBe(201);
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).toMatchObject({ ttlSeconds: -1 });
  });
});

describe("labels", () => {
  it("stores labels with the VM and filters the list by them", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:read", "vm:write"]);
    const ci = await json(await create(t, key, { labels: { role: "ci", "actions/run": "42" } }));
    await create(t, key, { labels: { role: "dev" } });

    expect(ci).toMatchObject({ labels: { role: "ci", "actions/run": "42" } });
    expect(t.resources.find((row) => row.cmuxId === ci.id)?.labels).toEqual({ role: "ci", "actions/run": "42" });
    expect(t.upstream.callsTo("POST", /^\/v5\/vms$/)[0]?.json).not.toHaveProperty("labels");

    const filtered = await json(await t.request("/v1/vms?label=role%3Dci&label=actions%2Frun%3D42", bearer(key)));
    expect(filtered).toMatchObject({ items: [{ id: ci.id }] });
    expect(Array.isArray(filtered.items) ? filtered.items.length : -1).toBe(1);

    const read = await json(await t.request(`/v1/vms/${String(ci.id)}`, bearer(key)));
    expect(read.labels).toEqual({ role: "ci", "actions/run": "42" });
  });

  it("rejects bad label keys, values and counts", async () => {
    const t = await harness();
    const key = await t.addKey(TENANT_A, ["vm:write"]);
    const many = Object.fromEntries(Array.from({ length: 17 }, (_, index) => [`k${index}`, "v"]));
    for (const labels of [{ "Bad Key": "v" }, { role: "has space" }, many]) {
      expect((await create(t, key, { labels })).status).toBe(400);
    }
    expect(t.upstreamRequests).toHaveLength(0);
  });
});

describe("exec options and file mode", () => {
  it("passes linuxUser and stdin to the VM", async () => {
    const t = await harness();
    const { vmId } = t.addVm(TENANT_A);
    const key = await t.addKey(TENANT_A, ["vm:exec"]);

    const response = await t.request(`/v1/vms/${vmId}/exec`, bearer(key), {
      method: "POST",
      body: { command: "cat", linuxUser: "agent", stdinBase64: btoa("hello"), timeoutMs: 300_000 },
    });

    expect(response.status).toBe(200);
    expect(t.upstream.callsTo("POST", /exec-await$/)[0]?.json).toEqual({
      command: "cat",
      linuxUser: "agent",
      stdin: btoa("hello"),
      timeoutMs: 300_000,
    });
  });

  it("writes a file with a mode", async () => {
    const t = await harness();
    const { vmId } = t.addVm(TENANT_A);
    const key = await t.addKey(TENANT_A, ["vm:files"]);

    const response = await t.send(`/v1/vms/${vmId}/files/content?path=%2Fusr%2Flocal%2Fbin%2Fagent&mode=493`, bearer(key), "PUT", new Uint8Array([1]));

    expect(response.status).toBe(204);
    expect(t.upstream.callsTo("PUT", /fs\/write$/)[0]?.search.get("mode")).toBe("493");
  });
});

