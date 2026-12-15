/**
 * The lookup of the paused-VM address release (src/upstream/address-release.ts): where each VM belongs, from its live
 * mesh member row and its mesh's ownership row. A VM with no live member row, a deleted VM or mesh, or a mesh with no
 * recorded provider network is absent, so the sweep never releases what it could not put back.
 */
import { Effect, Schema } from "effect";
import { SqlClient, StoreError } from "./sql.ts";
import type { MemberNetwork } from "../upstream/address-release.ts";

const Row = Schema.Struct({ vm_cmux_id: Schema.String, tenant_id: Schema.String, network: Schema.String, ipv4: Schema.NullOr(Schema.String) });

export const memberNetworks = (cmuxIds: ReadonlyArray<string>): Effect.Effect<ReadonlyMap<string, MemberNetwork>, StoreError, SqlClient> =>
  Effect.gen(function* () {
    if (cmuxIds.length === 0) return new Map<string, MemberNetwork>();
    const sql = yield* SqlClient;
    const rows = yield* sql.query(
      "addressRelease.memberNetworks",
      `SELECT m.vm_cmux_id, m.tenant_id, mr.upstream_id AS network, m.ipv4 FROM cmux_vm.mesh_members m
         JOIN cmux_vm.resources mr ON mr.tenant_id = m.tenant_id AND mr.kind = 'mesh' AND mr.cmux_id = m.mesh_cmux_id
          AND mr.deleted_at IS NULL AND mr.upstream_id IS NOT NULL
         JOIN cmux_vm.resources vr ON vr.tenant_id = m.tenant_id AND vr.kind = 'vm' AND vr.cmux_id = m.vm_cmux_id AND vr.deleted_at IS NULL
        WHERE m.detached_at IS NULL AND m.vm_cmux_id IN (SELECT jsonb_array_elements_text($1::text::jsonb))`,
      [JSON.stringify(cmuxIds)],
    );
    const decoded = yield* Schema.decodeUnknown(Schema.Array(Row))(rows).pipe(
      Effect.mapError((cause) => new StoreError({ operation: "addressRelease.memberNetworks", cause })),
    );
    const out = new Map<string, MemberNetwork>();
    for (const row of decoded) out.set(row.vm_cmux_id, { tenantId: row.tenant_id, network: row.network, ipv4: row.ipv4 });
    const result: ReadonlyMap<string, MemberNetwork> = out;
    return result;
  });

/**
 * Before the sweep releases a VM's address: its live member row no longer says the VM holds its network
 * (migration 0020), so the VM's next start reads the provider and re-attaches it (handlers/vms.ts reattachMeshAddress).
 */
export const clearNetworkHeld = (tenantId: string, vmCmuxId: string): Effect.Effect<void, StoreError, SqlClient> =>
  Effect.flatMap(SqlClient, (sql) => sql.query(
    "addressRelease.clearNetworkHeld",
    `UPDATE cmux_vm.mesh_members SET network_held = false WHERE tenant_id = $1 AND vm_cmux_id = $2 AND detached_at IS NULL`,
    [tenantId, vmCmuxId],
  )).pipe(Effect.asVoid);
