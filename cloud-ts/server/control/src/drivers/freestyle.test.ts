// The provider driver's own rules, against the fake API: what it sends, what it repeats, and
// what it does with a lost answer. The fake starts a machine-agent process per VM, but these
// tests point it at a control URL nobody serves; linking is the conformance suite's business.

import { afterAll, beforeAll, expect, test } from "bun:test";
import { SIZES } from "@cloud-ts/protocol";
import { ProviderError } from "./freestyle-api.ts";
import { FreestyleDriver, GUEST, PROVIDER_SIZES } from "./freestyle.ts";
import { FakeFreestyle } from "./testing/fake-freestyle.ts";
import type { MachineBoot } from "./types.ts";

let fake: FakeFreestyle;
let driver: FreestyleDriver;
const boot = (machineId: string, over: Partial<MachineBoot> = {}): MachineBoot => ({
  machineId,
  token: `tok_${machineId}`,
  controlUrl: "ws://127.0.0.1:9/v1/machine",
  warm: "",
  env: {},
  ...over,
});
const count = (method: string, suffix: string) => fake.calls.filter((c) => c.method === method && c.path.endsWith(suffix) && c.status < 400).length;
const bootFile = (id: string) => JSON.parse(fake.guestFile(id, GUEST.bootFile)!) as Record<string, unknown>;

beforeAll(() => {
  fake = new FakeFreestyle(`/tmp/cloud-ts-fake-${process.pid}`);
  driver = new FreestyleDriver({ api: { apiKey: fake.apiKey, baseUrl: fake.baseUrl }, image: fake.image, slugPrefix: "t-", retryDelayMs: 5 });
});
afterAll(() => fake.stop());

test("the size ladder is the current Cloud's, sm to 2xl, and no smaller than the protocol's vCPU and memory", () => {
  expect(Object.keys(PROVIDER_SIZES)).toEqual(["sm", "md", "lg", "xl", "2xl"]);
  expect(PROVIDER_SIZES.sm).toEqual({ cpu: 2, memoryMiB: 4096, storageMiB: 16384 });
  expect(PROVIDER_SIZES["2xl"]).toEqual({ cpu: 32, memoryMiB: 65536, storageMiB: 131072 });
  for (const [k, v] of Object.entries(PROVIDER_SIZES)) {
    expect(v.cpu).toBe(SIZES[k as keyof typeof SIZES].vcpu);
    expect(v.memoryMiB).toBe(SIZES[k as keyof typeof SIZES].memGiB * 1024);
  }
});

test("create boots the image, writes the boot file with the VM's own id, and needs no resize at sm", async () => {
  const { providerId } = await driver.create({ size: "sm", boot: boot("m_aa01", { env: { MODEL_ROUTE: "https://route.example" } }) });
  const vm = fake.vms.get(providerId)!;
  expect(vm.slug).toBe("t-m-aa01");
  expect(vm.snapshotId).toBe(fake.image);
  expect(vm.metadata.cts_machine).toBe("m_aa01");
  const f = bootFile(providerId);
  expect(f).toMatchObject({ machineId: "m_aa01", token: "tok_m_aa01", instance: providerId, env: { MODEL_ROUTE: "https://route.example" } });
  expect(typeof f.t0).toBe("number");
  expect(count("POST", "/resize")).toBe(0);
});

test("create is keyed by the machine id: a repeat, or a create whose answer was lost, yields the same VM", async () => {
  const first = await driver.create({ size: "sm", boot: boot("m_aa02") });
  const again = await driver.create({ size: "sm", boot: boot("m_aa02") });
  expect(again.providerId).toBe(first.providerId);

  fake.loseAnswerOf("POST /v5/vms");
  const lost = await driver.create({ size: "sm", boot: boot("m_aa03") });
  expect([...fake.vms.values()].filter((v) => v.slug === "t-m-aa03").length).toBe(1);
  expect(fake.vms.get(lost.providerId)!.slug).toBe("t-m-aa03");
  expect(bootFile(lost.providerId).machineId).toBe("m_aa03");
});

test("create never adopts a VM that holds the slug for another machine", async () => {
  const other = new FreestyleDriver({ api: { apiKey: fake.apiKey, baseUrl: fake.baseUrl }, image: fake.image, slugPrefix: "t-m-" });
  await other.create({ size: "sm", boot: boot("bb01") }); // slug t-m-bb01, machine "bb01"
  await expect(driver.create({ size: "sm", boot: boot("m_bb01") })).rejects.toBeInstanceOf(ProviderError); // same slug, machine "m_bb01"
});

test("a larger size is grown after create, and a per-size image needs no resize", async () => {
  const { providerId } = await driver.create({ size: "lg", boot: boot("m_cc01") });
  expect(fake.vms.get(providerId)!.resources).toEqual({ cpu: 8, memory: 16384, storage: 65536 });

  // An image baked at md: the create starts at md.
  const md = await driver.snapshot((await driver.create({ size: "md", boot: boot("m_cc02") })).providerId);
  const sized = new FreestyleDriver({ api: { apiKey: fake.apiKey, baseUrl: fake.baseUrl }, image: { sm: fake.image, md: md.snapshotId }, slugPrefix: "t-" });
  const before = count("POST", "/resize");
  const r = await sized.create({ size: "md", boot: boot("m_cc03") });
  expect(fake.vms.get(r.providerId)!.resources.cpu).toBe(4);
  expect(count("POST", "/resize")).toBe(before);
});

test("resize only grows: a repeat makes no call, a smaller size is refused", async () => {
  const { providerId } = await driver.create({ size: "sm", boot: boot("m_dd01") });
  await driver.resize(providerId, "md");
  const calls = count("POST", "/resize");
  await driver.resize(providerId, "md");
  expect(count("POST", "/resize")).toBe(calls);
  await expect(driver.resize(providerId, "sm")).rejects.toThrow(/only grows/);
  expect(fake.vms.get(providerId)!.resources.cpu).toBe(4);
});

test("pause parks the agent first; a repeated pause does not touch (and so wake) the guest", async () => {
  const { providerId } = await driver.create({ size: "sm", boot: boot("m_ee01") });
  const execs = count("POST", "/exec-await");
  await driver.pause(providerId);
  expect(fake.state(providerId)).toBe("paused");
  expect(count("POST", "/exec-await")).toBe(execs + 1);
  await driver.pause(providerId);
  expect(fake.state(providerId)).toBe("paused");
  expect(count("POST", "/exec-await")).toBe(execs + 1);
});

test("resume rewrites the boot file after every pause, and otherwise only when it changed", async () => {
  const b = boot("m_ff01");
  const { providerId } = await driver.create({ size: "sm", boot: b });
  await driver.pause(providerId);
  const writes = count("PUT", "/fs/write");
  await driver.resume(providerId, b); // after a pause: the rewrite says "dial now"
  expect(fake.state(providerId)).toBe("running");
  expect(count("PUT", "/fs/write")).toBe(writes + 1);
  await driver.resume(providerId, b); // already running, nothing changed
  expect(count("PUT", "/fs/write")).toBe(writes + 1);
  // A pause long before the resume too: the agent may see no gap in its clocks after a resume.
  await driver.pause(providerId);
  await Bun.sleep(2100);
  await driver.resume(providerId, b);
  expect(count("PUT", "/fs/write")).toBe(writes + 2);
  await driver.resume(providerId, { ...b, controlUrl: "ws://127.0.0.1:9/v2/machine" }); // the control plane moved
  expect(count("PUT", "/fs/write")).toBe(writes + 3);
  expect(bootFile(providerId).controlUrl).toBe("ws://127.0.0.1:9/v2/machine");
});

test("destroy, pause and deleteSnapshot of something already gone are no-ops; resume of it is an error", async () => {
  const { providerId } = await driver.create({ size: "sm", boot: boot("m_gg01") });
  const { snapshotId } = await driver.snapshot(providerId);
  await driver.destroy(providerId);
  await driver.destroy(providerId);
  await driver.destroy("");
  await driver.pause(providerId);
  await driver.deleteSnapshot(snapshotId);
  await driver.deleteSnapshot(snapshotId);
  await expect(driver.resume(providerId, boot("m_gg01"))).rejects.toBeInstanceOf(ProviderError);
});

test("snapshot is taken once, also when the answer is lost or the provider faults first", async () => {
  const { providerId } = await driver.create({ size: "sm", boot: boot("m_gg03") });
  const before = fake.snapshots.size;
  fake.loseAnswerOf("/snapshot");
  const a = await driver.snapshot(providerId);
  expect(fake.snapshots.has(a.snapshotId)).toBe(true);
  expect(fake.snapshots.size).toBe(before + 1);
  fake.failOnce("/snapshot");
  const b = await driver.snapshot(providerId);
  expect(fake.snapshots.has(b.snapshotId)).toBe(true);
  expect(fake.snapshots.size).toBe(before + 2);
});

test("a resize the provider faults on is waited out, not failed", async () => {
  const { providerId } = await driver.create({ size: "sm", boot: boot("m_dd02") });
  fake.loseAnswerOf("/resize"); // applied in the background, the call itself failed
  await driver.resize(providerId, "lg");
  expect(fake.vms.get(providerId)!.resources.cpu).toBe(8);
  fake.failOnce("/resize"); // not applied: asked again
  await driver.resize(providerId, "xl");
  expect(fake.vms.get(providerId)!.resources.cpu).toBe(16);
});

test("deleteSnapshot retries a server fault, and treats one as success once the snapshot is gone", async () => {
  const { providerId } = await driver.create({ size: "sm", boot: boot("m_gg02") });
  const a = await driver.snapshot(providerId);
  fake.failOnce(`DELETE /v5/snapshots/${a.snapshotId}`); // not applied: the retry deletes it
  await driver.deleteSnapshot(a.snapshotId);
  expect(fake.snapshots.has(a.snapshotId)).toBe(false);
  const b = await driver.snapshot(providerId);
  fake.loseAnswerOf(`DELETE /v5/snapshots/${b.snapshotId}`); // applied, answer lost: nothing to retry
  await driver.deleteSnapshot(b.snapshotId);
  expect(fake.snapshots.has(b.snapshotId)).toBe(false);
});

test("the key never appears in an error", async () => {
  const bad = new FreestyleDriver({ api: { apiKey: "wrong-key-123", baseUrl: fake.baseUrl }, image: fake.image });
  const e = await bad.create({ size: "sm", boot: boot("m_hh01") }).catch((x) => x as Error);
  expect(e).toBeInstanceOf(ProviderError);
  expect((e as Error).message).not.toContain("wrong-key-123");
});

test(
  "a clone holding its source's boot file never says hello, also when its first dials fail",
  async () => {
    // A control plane that is down at first, so both agents fall into their retry loops.
    const probe = Bun.serve({ port: 0, fetch: () => new Response("") });
    const port = probe.port;
    probe.stop(true);
    const source = await driver.create({ size: "sm", boot: boot("m_ii01", { controlUrl: `ws://127.0.0.1:${port}/v1/machine` }) });
    const { snapshotId } = await driver.snapshot(source.providerId);
    // The clone is made behind the driver's back: nobody writes it a boot file of its own.
    const res = await fetch(`${fake.baseUrl}/v5/vms`, {
      method: "POST",
      headers: { authorization: `Bearer ${fake.apiKey}`, "content-type": "application/json" },
      body: JSON.stringify({ snapshotId, firewall: { rules: [] } }),
    });
    const clone = (await res.json()) as { id: string };
    expect(bootFile(clone.id).instance).toBe(source.providerId);

    await Bun.sleep(2000); // both agents have started, and every first attempt has failed
    const hellos: string[] = [];
    const control = Bun.serve({
      port,
      fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
      websocket: {
        message: (ws, raw) => {
          const { op } = JSON.parse(String(raw)) as { op: string };
          hellos.push(op);
          // As every control plane does; a source left without an answer dials again.
          if (op === "hello") ws.send(JSON.stringify({ op: "link.seq", seq: null }));
        },
      },
    });
    try {
      for (let i = 0; i < 800 && hellos.length === 0; i++) await Bun.sleep(10);
      expect(hellos).toEqual(["hello"]); // the source
      await Bun.sleep(6000); // longer than the longest wait between the clone's tries
      expect(hellos).toEqual(["hello"]);
    } finally {
      control.stop(true);
    }
  },
  20_000,
);
