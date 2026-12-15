-- Additive only. A start or resume of a mesh member VM read the provider's VM to learn whether the paused-VM
-- address release (RFD 0250) had taken it off its network: one provider round trip before every start of a
-- member VM, in series with the start itself. network_held records that a start found (or put) the VM on its
-- network; the release sweep clears it before it releases the address, so a start reads the provider only
-- when the VM may have been released (src/handlers/vms.ts reattachMeshAddress). Old rows read false: their
-- next start reads the provider once, as before.
--
-- Apply through the versioned migration runner before deploying code (the Worker's UPDATE grant on
-- cmux_vm.mesh_members already covers the column). Roll back code first.
ALTER TABLE cmux_vm.mesh_members ADD COLUMN IF NOT EXISTS network_held boolean NOT NULL DEFAULT false;
