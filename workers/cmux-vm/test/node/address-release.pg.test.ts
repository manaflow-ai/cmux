/**
 * The paused-VM address release's lookup (src/db/address-release.ts, RFD 0250) on PGlite: only a VM with a live mesh
 * member row, in a live mesh with a recorded provider network, is named, so the sweep never releases what it could not
 * put back.
 */
import { Effect, Layer, Option } from "effect";
import { expect, it } from "vitest";
import ownership from "../../migrations/0001_cmux_vm_ownership.sql?raw";
import s2 from "../../migrations/0002_cmux_vm_display_name_audit.sql?raw";
import snapshots from "../../migrations/0003_cmux_vm_snapshot_parent.sql?raw";
import mesh from "../../migrations/0004_cmux_vm_mesh.sql?raw";
import networkHeld from "../../migrations/0020_cmux_vm_mesh_member_network_held.sql?raw";
import { clearNetworkHeld, memberNetworks } from "../../src/db/address-release.ts";
import { MeshStore, sqlMeshStoreLayer } from "../../src/db/mesh.ts";
import { TenantId } from "../../src/lib/ids.ts";
import { SqlClient, StoreError } from "../../src/db/sql.ts";
import { freshPg } from "./fresh-pglite.ts";

const vm = (n: number) => `vm_${String(n).padStart(26, "0")}`;
const meshId = (n: number) => `mesh_${String(n).padStart(26, "0")}`;

it("names live members of live meshes with their network and address, and nothing else", async () => {
  const pg = await freshPg();
  for (const migration of [ownership, s2, snapshots, mesh]) await pg.exec(migration);
  const resource = (cmuxId: string, kind: string, upstream: string | null, deleted = false) =>
    pg.query(`INSERT INTO cmux_vm.resources (cmux_id, tenant_id, kind, upstream_id, created_by, deleted_at) VALUES ($1, 'team_alpha', $2, $3, 'key:test', $4)`,
      [cmuxId, kind, upstream, deleted ? new Date() : null]);
  const memberRow = (m: string, v: string, ipv4: string | null, detached = false) =>
    pg.query(`INSERT INTO cmux_vm.mesh_members (mesh_cmux_id, vm_cmux_id, tenant_id, ipv4, detached_at) VALUES ($1, $2, 'team_alpha', $3, $4)`,
      [m, v, ipv4, detached ? new Date() : null]);
  await resource(meshId(1), "mesh", "vpc-a");
  await resource(meshId(2), "mesh", "vpc-gone", true);
  for (const n of [1, 2, 3, 4]) await resource(vm(n), "vm", `up-${n}`, n === 4);
  await resource(vm(5), "vm", "up-5");
  await memberRow(meshId(1), vm(1), "10.20.0.1"); // live member: named
  await memberRow(meshId(1), vm(2), null, true); // detached: absent
  await memberRow(meshId(2), vm(3), "10.30.0.3"); // deleted mesh: absent
  await memberRow(meshId(1), vm(4), "10.20.0.4"); // deleted VM: absent
  const sql = Layer.succeed(SqlClient, {
    query: (operation, text, params) =>
      Effect.tryPromise({ try: async () => (await pg.query(text, [...params])).rows, catch: (cause) => new StoreError({ operation, cause }) }),
  });
  const found = await Effect.runPromise(Effect.provide(memberNetworks([vm(1), vm(2), vm(3), vm(4), vm(5), vm(6)]), sql));
  expect([...found.entries()]).toEqual([[vm(1), { tenantId: "team_alpha", network: "vpc-a", ipv4: "10.20.0.1" }]]);
  expect([...(await Effect.runPromise(Effect.provide(memberNetworks([]), sql)))]).toEqual([]);
});

it("a start marks its member row held; the sweep clears the mark before a release; old rows read not held", async () => {
  const pg = await freshPg();
  for (const migration of [ownership, s2, snapshots, mesh]) await pg.exec(migration);
  await pg.query(`INSERT INTO cmux_vm.mesh_members (mesh_cmux_id, vm_cmux_id, tenant_id, ipv4) VALUES ($1, $2, 'team_alpha', '10.20.0.1')`, [meshId(1), vm(1)]);
  await pg.exec(networkHeld);
  const sql = Layer.succeed(SqlClient, {
    query: (operation, text, params) =>
      Effect.tryPromise({ try: async () => (await pg.query(text, [...params])).rows, catch: (cause) => new StoreError({ operation, cause }) }),
  });
  const run = <A>(effect: Effect.Effect<A, StoreError, MeshStore | SqlClient>) =>
    Effect.runPromise(Effect.provide(effect, Layer.provideMerge(sqlMeshStoreLayer, sql)));
  const tenant = TenantId.make("team_alpha");
  const read = () => run(Effect.flatMap(MeshStore, (store) => store.memberForStart(tenant, vm(1))));
  const first = await read();
  expect(Option.map(first, (row) => row.networkHeld)).toEqual(Option.some(false));
  await run(Effect.flatMap(MeshStore, (store) => store.markNetworkHeld(tenant, Option.getOrThrow(first))));
  expect(Option.map(await read(), (row) => row.networkHeld)).toEqual(Option.some(true));
  await run(clearNetworkHeld("team_alpha", vm(1)));
  expect(Option.map(await read(), (row) => row.networkHeld)).toEqual(Option.some(false));
  expect(await run(Effect.flatMap(MeshStore, (store) => store.memberForStart(tenant, vm(2))))).toEqual(Option.none());
});
