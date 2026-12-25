/**
 * Provider networking for the mesh experiment (cx-0op), as handlers see it:
 * private networks (a mesh), tunnels (a device's), VM membership and firewall
 * rules. The implementation that holds the provider key is
 * src/upstream/live-mesh.ts. Every method demands gdp-ts proofs about its
 * exact named arguments; provider ids come only from proofs or from a create
 * the caller was proven to be allowed.
 */
import type { Named } from "@gdp-ts/core";
import { Context, type Effect } from "effect";
import type { DeviceId, MeshId, TenantId, TunnelId, UpstreamId, VmId } from "../lib/ids.ts";
import type { MeshProtocol } from "../mesh/acl.ts";
import type { DeviceHoldsKey } from "../proofs/device-holds-key.ts";
import type { CallerActsOnDevice } from "../proofs/device-owner.ts";
import type { KeyHasScope } from "../proofs/key-has-scope.ts";
import type { OwnedMeshRule, SameMesh } from "../proofs/same-mesh.ts";
import type { TenantMayCreate } from "../proofs/tenant-may-create.ts";
import type { TenantOwnsResource } from "../proofs/tenant-owns-resource.ts";
import type { UpstreamError } from "./client.ts";
import type { PendingMeshCreation } from "../proofs/mesh-creation.ts";
import type { Option } from "effect";

/** A private network the provider just created. Only `createNetwork` makes one. */
export interface CreatedNetwork {
  readonly upstreamId: UpstreamId;
  readonly cidr: string;
}

/** What a device needs to bring its tunnel up. Never a private key. */
export interface TunnelInfo {
  /** The gateway's IPv4 address (never the provider's per-tunnel name, which carries the provider id). */
  readonly endpointHost: string;
  readonly endpointPort: number;
  readonly serverPublicKey: string;
  /** The client's address inside the tunnel (the WireGuard interface address). */
  readonly interfaceAddress: string;
  /** The device's address inside the mesh, as VMs see it; null if the provider gave none. */
  readonly meshAddress: string | null;
  /** The tunnel's routes (WireGuard AllowedIPs). */
  readonly allowedIps: ReadonlyArray<string>;
}

/** A tunnel the provider just created. Only `createTunnel` makes one. */
export interface CreatedTunnel {
  readonly upstreamId: UpstreamId;
  readonly info: TunnelInfo;
}

export interface CreatedRule {
  readonly upstreamRuleId: string;
}

export interface UpstreamMeshService {
  readonly recoverNetwork: <C, M>(mesh: Named<M, MeshId>, proofs: { readonly scope: KeyHasScope<C, "mesh:write">; readonly pending: PendingMeshCreation<C, M> }) => Effect.Effect<Option.Option<CreatedNetwork>, UpstreamError>;
  readonly createJournalledNetwork: <C, M>(mesh: Named<M, MeshId>, proofs: { readonly scope: KeyHasScope<C, "mesh:write">; readonly mayCreate: TenantMayCreate<C, "mesh">; readonly pending: PendingMeshCreation<C, M> }) => Effect.Effect<CreatedNetwork, UpstreamError>;
  readonly createNetwork: <C, M>(
    mesh: Named<M, MeshId>,
    proofs: { readonly scope: KeyHasScope<C, "mesh:write">; readonly mayCreate: TenantMayCreate<C, "mesh"> },
    options: { readonly tenantId: TenantId; readonly cidr: string },
  ) => Effect.Effect<CreatedNetwork, UpstreamError>;
  /** Undoes a create whose ownership row could not be written. Accepts only a value `createNetwork` returned. */
  readonly discardCreatedNetwork: (created: CreatedNetwork) => Effect.Effect<void, UpstreamError>;
  readonly deleteNetwork: <C, M>(
    mesh: Named<M, MeshId>,
    proofs: { readonly owns: TenantOwnsResource<C, M>; readonly scope: KeyHasScope<C, "mesh:write"> },
  ) => Effect.Effect<void, UpstreamError>;

  /**
   * Creates the device's tunnel with the device's own public key, routes
   * limited to the mesh (its IPv4 /20 and the provider's IPv6 /64 for it), attached to the mesh's network. Fails closed (and
   * deletes the tunnel) if the provider minted a private key.
   */
  readonly createTunnel: <C, M>(
    mesh: Named<M, MeshId>,
    proofs: {
      readonly owns: TenantOwnsResource<C, M>;
      readonly scope: KeyHasScope<C, "mesh:join">;
      readonly mayCreate: TenantMayCreate<C, "device">;
      /** The tunnel's client key is the key the device's install key signed for this mesh, never another. */
      readonly holds: DeviceHoldsKey<C, M>;
    },
    options: {
      readonly tenantId: TenantId;
      readonly deviceId: DeviceId;
      readonly routes: ReadonlyArray<string>;
    },
  ) => Effect.Effect<CreatedTunnel, UpstreamError>;
  /** Deletes a tunnel `createTunnel` or `findDeviceTunnel` returned; one already gone counts as deleted. */
  readonly discardCreatedTunnel: (created: CreatedTunnel) => Effect.Effect<void, UpstreamError>;
  /**
   * The tunnel a create for `device` made, found by the slug that create sent (its reply may have been lost): None when
   * the provider has no tunnel at that slug. Fails (touching nothing) when the tunnel there is not this device's on this
   * mesh. Only for a device id the store recorded as a create attempt on this mesh.
   */
  readonly findDeviceTunnel: <C, M, D>(
    mesh: Named<M, MeshId>,
    device: Named<D, DeviceId>,
    proofs: { readonly owns: TenantOwnsResource<C, M>; readonly scope: KeyHasScope<C, "mesh:join"> },
    options: { readonly tenantId: TenantId },
  ) => Effect.Effect<Option.Option<CreatedTunnel>, UpstreamError>;
  readonly getTunnel: <C, T>(
    tunnel: Named<T, TunnelId>,
    proofs: {
      readonly owns: TenantOwnsResource<C, T>;
      readonly scope: KeyHasScope<C, "mesh:read"> | KeyHasScope<C, "mesh:join">;
      readonly acts: CallerActsOnDevice<C, T>;
    },
  ) => Effect.Effect<TunnelInfo, UpstreamError>;
  /** A device's provider id is its tunnel's: this deletes exactly that tunnel (and the provider drops its rules). */
  readonly deleteDeviceTunnel: <C, D>(
    device: Named<D, DeviceId>,
    proofs: { readonly owns: TenantOwnsResource<C, D>; readonly scope: KeyHasScope<C, "mesh:join">; readonly acts: CallerActsOnDevice<C, D> },
  ) => Effect.Effect<void, UpstreamError>;

  /**
   * Replaces the device tunnel's client key with the key the install key
   * signed for this device (`rotate_tunnel_key`). The tunnel keeps its id,
   * routes and attachments; the server key changes. Fails (without returning
   * it) if the provider minted a private key.
   */
  readonly rotateTunnelKey: <C, D>(
    device: Named<D, DeviceId>,
    proofs: {
      readonly owns: TenantOwnsResource<C, D>;
      readonly scope: KeyHasScope<C, "mesh:join">;
      readonly acts: CallerActsOnDevice<C, D>;
      readonly holds: DeviceHoldsKey<C, D>;
    },
  ) => Effect.Effect<TunnelInfo, UpstreamError>;

  /** Puts the VM on the mesh's network (live; a VM is on at most one). Returns its IPv4 address there. */
  readonly attachVm: <C, M, V>(
    mesh: Named<M, MeshId>,
    vm: Named<V, VmId>,
    proofs: {
      readonly ownsMesh: TenantOwnsResource<C, M>;
      readonly ownsVm: TenantOwnsResource<C, V>;
      readonly meshScope: KeyHasScope<C, "mesh:write">;
      readonly vmScope: KeyHasScope<C, "vm:write">;
    },
  ) => Effect.Effect<{ readonly ipv4: string | null }, UpstreamError>;
  /** Read only the current address on this exact owned network. Never attaches a VM. */
  readonly readVmAddress: <C, M, V>(
    mesh: Named<M, MeshId>, vm: Named<V, VmId>,
    proofs: { readonly ownsMesh: TenantOwnsResource<C, M>; readonly ownsVm: TenantOwnsResource<C, V>;
      readonly meshScope: KeyHasScope<C, "mesh:read">; readonly vmScope: KeyHasScope<C, "vm:read"> },
  ) => Effect.Effect<{ readonly ipv4: string | null }, UpstreamError>;
  /**
   * Puts a member VM back on its mesh's network at `ipv4`, the address its member row records (RFD 0250: the paused-VM
   * address release, src/upstream/address-release.ts, took it off). The member row is the authority for the network, so
   * the caller's VM write scope is enough. Already there: nothing is sent (`sent` false). On another network: fails,
   * never moved. The recorded address taken meanwhile: attached at a fresh one, which is returned.
   */
  readonly reattachVm: <C, M, V>(
    mesh: Named<M, MeshId>,
    vm: Named<V, VmId>,
    proofs: { readonly ownsMesh: TenantOwnsResource<C, M>; readonly ownsVm: TenantOwnsResource<C, V>; readonly vmScope: KeyHasScope<C, "vm:write"> },
    ipv4: string | null,
  ) => Effect.Effect<{ readonly ipv4: string | null; readonly sent: boolean }, UpstreamError>;
  readonly detachVm: <C, V>(
    vm: Named<V, VmId>,
    proofs: { readonly ownsVm: TenantOwnsResource<C, V>; readonly vmScope: KeyHasScope<C, "vm:write"> },
  ) => Effect.Effect<void, UpstreamError>;

  /**
   * `{device's tunnel} -> {vm, protocol, port}`, or with `sourceCidr` the
   * device's published address `{cidr} -> {vm, protocol, port}` (an address
   * rule); both ends proven members of the same mesh of the caller's tenant.
   */
  readonly createRule: <C, M, S, D>(
    mesh: Named<M, MeshId>,
    source: Named<S, DeviceId>,
    destination: Named<D, VmId>,
    proofs: { readonly source: SameMesh<C, M, S>; readonly destination: SameMesh<C, M, D> },
    matcher: { readonly protocol: MeshProtocol | null; readonly port: number | null; readonly sourceCidr: string | null },
  ) => Effect.Effect<CreatedRule, UpstreamError>;
  readonly deleteRule: <C, M>(rule: OwnedMeshRule<C, M>) => Effect.Effect<void, UpstreamError>;
  /** Deletes a rule whose row could not be recorded; one already gone counts as deleted. Accepts only a value `createRule` returned. */
  readonly discardCreatedRule: (created: CreatedRule) => Effect.Effect<void, UpstreamError>;
}

export class UpstreamMesh extends Context.Tag("cmux-vm/UpstreamMesh")<UpstreamMesh, UpstreamMeshService>() {}
