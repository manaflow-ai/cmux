//! The fleet registry's path and load (placement reads it for holds, roles and tiers).

use super::role_holders::fold_role_holders;
use serde_json::Value;
use std::path::PathBuf;

/// fleet-registry.json: `FLEET_REGISTRY`, else the copy `reach --install`
/// renders, else the leo-workspace checkout.
pub fn registry_path() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("FLEET_REGISTRY").filter(|p| !p.is_empty()) {
        return Some(PathBuf::from(p));
    }
    let home = dirs::home_dir()?;
    [".ssh/config.d/fleet-registry.json", "Projects/leo-workspace/machines/fleet-registry.json"]
        .iter()
        .map(|p| home.join(p))
        .find(|p| p.is_file())
}

pub fn load_registry() -> Option<Value> {
    let mut registry: Value =
        serde_json::from_slice(&std::fs::read(registry_path()?).ok()?).ok()?;
    fold_role_holders(&mut registry);
    Some(registry)
}
