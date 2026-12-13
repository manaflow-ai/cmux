// Bakes the v2 machine image: a memory snapshot of a VM whose machine agent is running, has
// its ACP harnesses warm and holds no identity. A machine created from it wakes with all of
// that already done and only waits for its boot file (apps/machine/src/boot.ts).
//
//   FREESTYLE_ENV_FILE=~/.secrets/… bun server/image/build.ts --tag dev1
//   … --ttl 14400            # the snapshot deletes itself after 4 h (test bakes)
//   … --sizes md,lg          # also derive one snapshot per size, so a create needs no resize
//   … --keep-builder         # leave the builder VM running for inspection
//   … --update-lock          # accept a changed base snapshot id and write it to the lock
//
// Every input is in inputs.lock.json. The bake prints, and writes to out/manifest-<tag>.json,
// the snapshot ids, the agent binary's sha256 and the installed package list. Every VM and
// snapshot it makes is appended to out/resources-<tag>.jsonl before the next step runs, and
// every VM is deleted at the end, also when a step fails.

import { appendFileSync, mkdirSync } from "node:fs";
import { resolve } from "node:path";
import { parseArgs } from "node:util";
import type { MachineSize } from "@cloud-ts/protocol";
import { FreestyleApi, PUBLIC_EGRESS, type ProviderVm } from "../control/src/drivers/freestyle-api.ts";
import { apiKeyFromEnv, GUEST, PROVIDER_SIZES } from "../control/src/drivers/freestyle.ts";

const { values: a } = parseArgs({
  options: {
    tag: { type: "string", default: new Date().toISOString().replace(/[-:T]/g, "").slice(0, 12) },
    ttl: { type: "string" },
    sizes: { type: "string", default: "" },
    prefix: { type: "string", default: "cts2-" },
    "keep-builder": { type: "boolean", default: false },
    "update-lock": { type: "boolean", default: false },
    debug: { type: "boolean", default: false },
  },
});
const tag = a.tag!.toLowerCase().replace(/[^a-z0-9]+/g, "-");
const here = import.meta.dir;
const root = resolve(here, "../..");
const out = resolve(here, "out");
mkdirSync(out, { recursive: true });
const lockPath = resolve(here, "inputs.lock.json");
const lock = (await Bun.file(lockPath).json()) as {
  base: { slug: string; snapshotId: string };
  agent: { entry: string; bunTarget: string };
  adapters: Record<string, string>;
  warm: string;
};
const snapshotTtl = a.ttl ? { ttlSeconds: Number(a.ttl) } : {};

const calls: { operation: string; ms: number }[] = [];
const api = new FreestyleApi({ apiKey: apiKeyFromEnv(), onCall: (c) => calls.push({ operation: c.operation, ms: Math.round(c.ms) }) });
const ledger = resolve(out, `resources-${tag}.jsonl`);
const record = (kind: "vm" | "snapshot", id: string, note: string) => appendFileSync(ledger, `${JSON.stringify({ kind, id, note, at: new Date().toISOString() })}\n`);
const log = (s: string) => console.log(`[image ${tag}] ${s}`);
const vms: string[] = [];

async function sh(vm: string, command: string, timeoutMs = 120_000, user = "root") {
  const r = await api.exec(vm, { command, timeoutMs, linuxUser: user });
  if (r.statusCode !== 0) throw new Error(`guest command failed (${r.statusCode}): ${command.slice(0, 120)}\n${r.stdout ?? ""}\n${r.stderr ?? ""}`);
  return (r.stdout ?? "").trim();
}

async function createVm(slug: string, snapshotId: string, note: string): Promise<ProviderVm> {
  const vm = await api.createVm({
    slug,
    displayName: `cloud-ts image ${tag}: ${note}`,
    metadata: { cts_image: tag },
    snapshotId,
    ttlSeconds: 4 * 3600, // a builder never outlives its bake by long, whatever happens here
    firewall: { rules: [PUBLIC_EGRESS] },
  });
  record("vm", vm.id, note);
  vms.push(vm.id);
  return vm;
}

/** Quiet the guest for a memory snapshot: agent warm and parked, no stale page cache carried. */
async function settle(vm: string) {
  // Warm means: adapter spawned, `initialize` and `session/new` answered (the harness child is up).
  await sh(
    vm,
    `for i in $(seq 1 300); do pgrep -u ${GUEST.user} -f 'claude-agent-acp' >/dev/null && pgrep -u ${GUEST.user} -f -- '--session-id' >/dev/null && exit 0; sleep 0.2; done; echo "harness never warmed"; exit 1`,
    90_000,
  );
  await Bun.sleep(3000); // let the harness finish its start-up writes
  // Drop the page cache (it would ride in every clone's memory), then read back what the start path touches.
  await sh(
    vm,
    `rm -f ${GUEST.bootFile}; sync; echo 3 >/proc/sys/vm/drop_caches; cat /opt/cloud-ts/bin/* /usr/local/bin/node >/dev/null; find /opt/cloud-ts/npm -type f -size -64M -print0 | xargs -0 cat >/dev/null; sync`,
    120_000,
  );
}

let failed: unknown = null;
const manifest: Record<string, unknown> = { tag, at: new Date().toISOString(), lock };
try {
  // 1. The agent, one binary.
  const bin = resolve(out, `cloud-ts-machine-${tag}`);
  const build = Bun.spawnSync(["bun", "build", "--compile", "--minify", `--target=${lock.agent.bunTarget}`, lock.agent.entry, "--outfile", bin], {
    cwd: root,
    env: { ...process.env, BUN_OPTIONS: "" },
    stderr: "inherit",
  });
  if (build.exitCode !== 0) throw new Error("agent compile failed");
  const binBytes = await Bun.file(bin).bytes();
  const agentSha = new Bun.CryptoHasher("sha256").update(binBytes).digest("hex");
  log(`agent ${(binBytes.length / 1e6).toFixed(0)} MB sha256 ${agentSha}`);

  // 2. A builder VM from the pinned base.
  const builder = await createVm(`${a.prefix}bake-${tag}`, lock.base.slug, "builder");
  if (builder.snapshotId && builder.snapshotId !== lock.base.snapshotId) {
    if (!a["update-lock"]) throw new Error(`base ${lock.base.slug} is now ${builder.snapshotId}, the lock says ${lock.base.snapshotId}; rerun with --update-lock to accept`);
    lock.base.snapshotId = builder.snapshotId;
    await Bun.write(lockPath, `${JSON.stringify(lock, null, 2)}\n`);
    log(`lock updated: base ${builder.snapshotId}`);
  }
  log(`builder ${builder.id}`);

  // 3. Upload and install.
  await sh(builder.id, "mkdir -p /tmp/cloud-ts-image && chmod 777 /tmp/cloud-ts-image");
  await api.writeFile(builder.id, "/tmp/cloud-ts-image/cloud-ts-machine", binBytes, 0o755);
  for (const f of ["instance-id", "cloud-ts-machine.service", "machine.env", "setup.sh"]) {
    let text = await Bun.file(resolve(here, "guest", f)).text();
    if (f === "machine.env") text = text.replace(/^CLOUD_TS_WARM=.*$/m, `CLOUD_TS_WARM=${lock.warm}`) + (a.debug ? "CLOUD_TS_DEBUG=1\n" : "");
    await api.writeFile(builder.id, `/tmp/cloud-ts-image/${f}`, text, 0o755);
  }
  const got = await sh(builder.id, "sha256sum /tmp/cloud-ts-image/cloud-ts-machine | cut -d' ' -f1");
  if (got !== agentSha) throw new Error("agent binary changed in upload");
  const env = `CLAUDE_ACP_VERSION=${lock.adapters["@agentclientprotocol/claude-agent-acp"]} CODEX_ACP_VERSION=${lock.adapters["@zed-industries/codex-acp"]}`;
  await sh(builder.id, `env ${env} bash /tmp/cloud-ts-image/setup.sh`, 280_000);
  const packages = (await sh(builder.id, "cat /opt/cloud-ts/npm-packages.txt")).split("\n");
  const packagesSha = new Bun.CryptoHasher("sha256").update(packages.join("\n")).digest("hex");
  log(`installed ${packages.length} packages (list sha256 ${packagesSha.slice(0, 16)})`);

  // 4. Warm, settle, snapshot.
  await settle(builder.id);
  const image = await api.snapshotVm(builder.id, { slug: `${a.prefix}image-${tag}`, displayName: `cloud-ts image ${tag}`, ...snapshotTtl });
  record("snapshot", image.snapshotId, "image sm");
  log(`image ${image.snapshotId}`);
  const images: Partial<Record<MachineSize, string>> = { sm: image.snapshotId };

  // 5. One snapshot per larger size: grown, settled, snapshotted, so a create needs no resize.
  for (const size of a.sizes!.split(",").filter(Boolean) as MachineSize[]) {
    const want = PROVIDER_SIZES[size];
    const vm = await createVm(`${a.prefix}bake-${tag}-${size}`, image.snapshotId, `derive ${size}`);
    await api.resizeVm(vm.id, { cpu: want.cpu, memory: want.memoryMiB, storage: want.storageMiB });
    const seen = await sh(vm.id, "nproc; awk '/MemTotal/{print int($2/1024)}' /proc/meminfo");
    await settle(vm.id);
    const s = await api.snapshotVm(vm.id, { slug: `${a.prefix}image-${tag}-${size}`, displayName: `cloud-ts image ${tag} ${size}`, ...snapshotTtl });
    record("snapshot", s.snapshotId, `image ${size}`);
    images[size] = s.snapshotId;
    log(`image ${size} ${s.snapshotId} (guest sees ${seen.replace("\n", " vCPU, ")} MiB)`);
    await api.deleteVm(vm.id);
  }

  // 6. Smoke: a clone wakes with the agent running and warm, and knows it is a different VM.
  const t0 = performance.now();
  const clone = await createVm(`${a.prefix}smoke-${tag}`, image.snapshotId, "smoke clone");
  const createMs = Math.round(performance.now() - t0);
  const probe = await sh(
    clone.id,
    `kill -0 "$(cat ${GUEST.pidFile})" && pgrep -u ${GUEST.user} -f -- '--session-id' >/dev/null && /opt/cloud-ts/bin/instance-id`,
    20_000,
    GUEST.user,
  );
  if (probe !== clone.id) throw new Error(`smoke: clone reports instance ${probe}, expected ${clone.id}`);
  log(`smoke ok: clone up in ${createMs} ms, agent and warm harness alive, instance id is the clone's`);
  await api.deleteVm(clone.id);

  Object.assign(manifest, { images, agentSha256: agentSha, packagesSha256: packagesSha, packages, smoke: { createMs } });
} catch (e) {
  failed = e;
} finally {
  if (!a["keep-builder"]) for (const id of vms) await api.deleteVm(id).catch((e) => log(`could not delete ${id}: ${(e as Error).message}`));
}
if (failed) {
  console.error(failed);
  process.exit(1);
}
manifest.calls = calls;
await Bun.write(resolve(out, `manifest-${tag}.json`), `${JSON.stringify(manifest, null, 2)}\n`);
log(`manifest ${resolve(out, `manifest-${tag}.json`)}`);
console.log(JSON.stringify({ images: manifest.images }));
