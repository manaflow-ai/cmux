//! The Firecracker API calls that configure and start a fresh machine, in their order.

use std::path::Path;

use serde_json::json;

use super::{Host, disk_limit, mmds_config, mmds_data};
use crate::fc;

impl Host {
    /// Boot source, root drive (with the S8 disk limit when set), machine size, NIC, vsock,
    /// MMDS, then InstanceStart, on the machine's API socket `api`.
    pub(super) async fn boot_calls(
        &self,
        api: &Path,
        kernel: &Path,
        boot_args: &str,
        vcpus: u8,
        mem_mib: u32,
        id: &str,
    ) -> anyhow::Result<()> {
        let boot = json!({"kernel_image_path": kernel, "boot_args": boot_args});
        let mut drive = disk_limit::rootfs_drive(self.cfg.disk_mbps, self.cfg.disk_iops);
        if self.cfg.shared_base {
            // The shared read-only base is root (/dev/vda); the machine's own disk, still rate
            // limited, is its writable overlay (/dev/vdb).
            let (base_path, base) = super::boot_drives(true).remove(0);
            fc::call(api, "PUT", base_path, Some(&base)).await?;
            drive["is_root_device"] = json!(false);
        }
        let size = json!({"vcpu_count": vcpus, "mem_size_mib": mem_mib});
        let nic = json!({"iface_id": "eth0", "host_dev_name": "tap0"});
        let vsock = json!({"guest_cid": 3, "uds_path": self.vsock_uds()});
        fc::call(api, "PUT", "/boot-source", Some(&boot)).await?;
        fc::call(api, "PUT", "/drives/rootfs", Some(&drive)).await?;
        fc::call(api, "PUT", "/machine-config", Some(&size)).await?;
        fc::call(api, "PUT", "/network-interfaces/eth0", Some(&nic)).await?;
        fc::call(api, "PUT", "/vsock", Some(&vsock)).await?;
        fc::call(api, "PUT", "/mmds/config", Some(&mmds_config())).await?;
        fc::call(api, "PUT", "/mmds", Some(&mmds_data(id))).await?;
        fc::call(api, "PUT", "/actions", Some(&json!({"action_type": "InstanceStart"}))).await?;
        Ok(())
    }
}
