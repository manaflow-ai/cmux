import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { randomUUID } from "node:crypto";
import * as Effect from "effect/Effect";
import postgres, { type Sql } from "postgres";
import { closeCloudDbForTests } from "../db/client";
import { VmRepository, VmRepositoryLive } from "../services/vms/repository";

const runDbTests = process.env.CMUX_DB_TEST === "1";
const dbTest = runDbTests ? test : test.skip;
const DAY_MS = 24 * 60 * 60 * 1000;

let sql: Sql | null = null;

beforeAll(() => {
  if (!runDbTests) return;
  const url = process.env.DIRECT_DATABASE_URL ?? process.env.DATABASE_URL;
  if (!url) throw new Error("DATABASE_URL is required when CMUX_DB_TEST=1");
  sql = postgres(url, { max: 1 });
});

afterAll(async () => {
  await closeCloudDbForTests();
  await sql?.end();
});

const daysAgo = (days: number) => new Date(Date.now() - days * DAY_MS);

async function seedNetwork(userId: string, idleDays: number): Promise<string> {
  const at = daysAgo(idleDays);
  const [row] = await sql!`
    insert into cloud_vm_networks (user_id, provider, provider_network_id, created_at, updated_at)
    values (${userId}, 'freestyle', ${`vpc-${randomUUID()}`}, ${at}, ${at})
    returning id`;
  return row!.id as string;
}

async function seedVm(userId: string, status: string, idleDays: number): Promise<void> {
  const at = daysAgo(idleDays);
  await sql!`
    insert into cloud_vms (id, user_id, provider, provider_vm_id, image_id, status, created_at, updated_at)
    values (${randomUUID()}, ${userId}, 'freestyle', ${`vm-${randomUUID()}`}, 'sh-test', ${status}, ${at}, ${at})`;
}

async function seedTunnel(userId: string, networkId: string, revoked: boolean): Promise<void> {
  const [grant] = await sql!`
    insert into cloud_vm_access_grants (user_id, device_id) values (${userId}, ${`mac-${randomUUID()}`})
    returning id`;
  const at = daysAgo(60);
  await sql!`
    insert into cloud_vm_tunnels (
      user_id, network_id, access_grant_id, provider, provider_tunnel_id,
      device_fingerprint, tunnel_purpose, client_public_key, created_at, updated_at, revoked_at
    ) values (
      ${userId}, ${networkId}, ${grant!.id}, 'freestyle', ${`tun-${randomUUID()}`},
      'build', 'browser', 'key', ${at}, ${at}, ${revoked ? at : null}
    )`;
}

describe("idle network candidates", () => {
  dbTest("returns only networks with no live or recent machine and no live tunnel, and deletes them under the lock", async () => {
    const run = randomUUID();
    const user = (name: string) => `user-netreap-${name}-${run}`;
    const users = ["empty", "destroyed", "revoked-tunnel", "running", "paused", "failed", "recent-destroy", "tunnel", "fresh"].map(user);
    try {
      const empty = await seedNetwork(user("empty"), 30);
      const destroyed = await seedNetwork(user("destroyed"), 30);
      await seedVm(user("destroyed"), "destroyed", 40);
      const revokedTunnel = await seedNetwork(user("revoked-tunnel"), 30);
      await seedTunnel(user("revoked-tunnel"), revokedTunnel, true);

      await seedNetwork(user("running"), 30);
      await seedVm(user("running"), "running", 40);
      await seedNetwork(user("paused"), 30);
      await seedVm(user("paused"), "paused", 40);
      await seedNetwork(user("failed"), 30);
      await seedVm(user("failed"), "failed", 40);
      await seedNetwork(user("recent-destroy"), 30);
      await seedVm(user("recent-destroy"), "destroyed", 2);
      const live = await seedNetwork(user("tunnel"), 30);
      await seedTunnel(user("tunnel"), live, false);
      await seedNetwork(user("fresh"), 2);

      const idleBefore = daysAgo(14);
      const { candidates, total, deletedLive, deletedEmpty } = await Effect.runPromise(Effect.gen(function* () {
        const repo = yield* VmRepository;
        const candidates = yield* repo.listIdleNetworkCandidates!({ idleBefore, limit: 10_000 });
        const total = yield* repo.countIdleNetworkCandidates!({ idleBefore });
        const deletedLive = yield* repo.deleteIdleNetwork!({ id: live, idleBefore });
        const deletedEmpty = yield* repo.deleteIdleNetwork!({ id: empty, idleBefore });
        return { candidates, total, deletedLive, deletedEmpty };
      }).pipe(Effect.provide(VmRepositoryLive)));

      const ours = candidates.filter((row) => users.includes(row.userId)).map((row) => row.id).sort();
      expect(ours).toEqual([empty, destroyed, revokedTunnel].sort());
      expect(total).toBeGreaterThanOrEqual(3);
      expect(deletedLive).toBe(false);
      expect(deletedEmpty).toBe(true);
      const [left] = await sql!`select count(*)::int as n from cloud_vm_networks where id = ${empty}`;
      expect(left!.n).toBe(0);
    } finally {
      await sql!`delete from cloud_vm_networks where user_id = any(${users})`;
      await sql!`delete from cloud_vm_access_grants where user_id = any(${users})`;
      await sql!`delete from cloud_vms where user_id = any(${users})`;
    }
  });
});
