//! An agent tab's key across relaunch (the Mac app's `AgentTabKey`): forked
//! and SSH machines may reuse a durable tab id, so the launch-wake file names
//! the machine of an id two machines list. Pure.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// A tab id and the daemon (machine) that lists it; "" is the local daemon.
#[derive(Clone, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AgentTabKey {
    pub machine: String,
    pub key: String,
}

const SEPARATOR: char = '\0';

impl AgentTabKey {
    /// The key the launch-wake file stores: the bare id unless another
    /// machine lists it too (so old bare keys stay readable).
    pub fn relaunch_storage_key(&self, duplicate_ids: &BTreeSet<String>) -> String {
        if self.machine.is_empty() || !duplicate_ids.contains(&self.key) {
            return self.key.clone();
        }
        format!("{}{SEPARATOR}{}", self.machine, self.key)
    }

    /// The stored keys that may name this tab, the machine's first.
    pub fn relaunch_key_candidates(&self) -> Vec<String> {
        if self.machine.is_empty() {
            vec![self.key.clone()]
        } else {
            vec![format!("{}{SEPARATOR}{}", self.machine, self.key), self.key.clone()]
        }
    }

    /// Reads a stored key: a separator past the first character splits machine and id.
    pub fn from_relaunch_storage_key(stored: &str) -> Self {
        match stored.split_once(SEPARATOR) {
            Some((machine, key)) if !machine.is_empty() => {
                AgentTabKey { machine: machine.to_string(), key: key.to_string() }
            }
            _ => AgentTabKey { machine: String::new(), key: stored.to_string() },
        }
    }
}

/// The tab ids more than one machine lists (one tab listed twice is no duplicate).
pub fn duplicate_ids(keys: &[AgentTabKey]) -> BTreeSet<String> {
    let mut machines: BTreeMap<&str, BTreeSet<&str>> = BTreeMap::new();
    for key in keys {
        machines.entry(&key.key).or_default().insert(&key.machine);
    }
    machines.into_iter().filter(|(_, held)| held.len() > 1).map(|(id, _)| id.to_string()).collect()
}

#[cfg(test)]
#[path = "tabs_agent_key_tests.rs"]
mod tests;
