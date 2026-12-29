//! The ACL policy: Tailscale-shaped JSON, default deny.
//!
//! ```json
//! {
//!   "groups": { "group:eng": ["user:lawrence"] },
//!   "tagOwners": { "tag:fleet": ["group:eng"] },
//!   "acls": [ { "action": "accept", "src": ["group:eng"], "dst": ["tag:fleet:22,7319"] } ]
//! }
//! ```
//!
//! Selectors: `*`, `user:<id>`, `group:<name>`, `tag:<name>`, `node:<id>`.
//! A destination adds `:<ports>`: `*`, a port, a range `a-b`, or a comma
//! list of those. A tagged node is owned by its tags: `user:` and `group:`
//! selectors never match it.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt;

use serde::{Deserialize, Serialize};

use crate::BorrowedStr;

const MAX_POLICY_BYTES: usize = 256 * 1024;
const MAX_RULES: usize = 1000;
const MAX_LIST: usize = 256;

/// An inclusive port range.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct PortRange {
    pub first: u16,
    pub last: u16,
}

impl PortRange {
    pub const ALL: Self = Self { first: 1, last: 65535 };

    #[inline]
    pub fn contains(&self, port: u16) -> bool {
        self.first <= port && port <= self.last
    }

    #[inline]
    pub fn any_contains(ranges: &[Self], port: u16) -> bool {
        ranges.iter().any(|range| range.contains(port))
    }

    /// Sort and merge overlapping or adjacent ranges in place.
    pub fn normalize(ranges: &mut Vec<Self>) {
        if ranges.len() <= 1 {
            return;
        }
        ranges.sort_unstable();
        let mut write = 0usize;
        let Some(&first) = ranges.first() else { return };
        let mut current = first;
        for read in 1..ranges.len() {
            let Some(&range) = ranges.get(read) else { break };
            if range.first <= current.last.saturating_add(1) {
                current.last = current.last.max(range.last);
            } else {
                if let Some(slot) = ranges.get_mut(write) {
                    *slot = current;
                }
                write = write.saturating_add(1);
                current = range;
            }
        }
        if let Some(slot) = ranges.get_mut(write) {
            *slot = current;
        }
        ranges.truncate(write.saturating_add(1));
    }
}

/// What the policy needs to know about a node.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NodeIdentity {
    pub id: String,
    /// The owning user for an untagged node.
    pub user: Option<String>,
    /// Tags with their `tag:` prefix.
    pub tags: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PolicyError(String);

impl fmt::Display for PolicyError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for PolicyError {}

fn error(message: impl Into<String>) -> PolicyError {
    PolicyError(message.into())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct PolicyFile<'a> {
    #[serde(default, borrow)]
    groups: HashMap<BorrowedStr<'a>, Vec<BorrowedStr<'a>>>,
    #[serde(default, borrow)]
    tag_owners: HashMap<BorrowedStr<'a>, Vec<BorrowedStr<'a>>>,
    #[serde(default, borrow)]
    acls: Vec<RuleFile<'a>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RuleFile<'a> {
    #[serde(borrow)]
    action: BorrowedStr<'a>,
    #[serde(borrow)]
    src: Vec<BorrowedStr<'a>>,
    #[serde(borrow)]
    dst: Vec<BorrowedStr<'a>>,
}

/// 256-bit group membership mask (`MAX_LIST == 256`), enabling O(1) bit-test
/// group matching with zero hash/tree lookups per rule evaluation.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct GroupBits([u64; 4]);

impl GroupBits {
    #[inline]
    fn set(&mut self, index: usize) {
        if let Some(word) = self.0.get_mut(index >> 6) {
            *word |= 1u64 << (index & 63);
        }
    }

    #[inline]
    fn contains(self, index: usize) -> bool {
        self.0.get(index >> 6).is_some_and(|word| (word & (1u64 << (index & 63))) != 0)
    }

    #[inline]
    fn intersects(self, other: Self) -> bool {
        let [a0, a1, a2, a3] = self.0;
        let [b0, b1, b2, b3] = other.0;
        ((a0 & b0) | (a1 & b1) | (a2 & b2) | (a3 & b3)) != 0
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Selector {
    Any,
    User(String),
    Group(usize),
    Tag(String),
    Node(String),
}

#[derive(Clone, Debug, Default)]
struct TagOwners {
    groups: GroupBits,
    users: Vec<String>,
}

#[derive(Clone, Debug)]
struct Rule {
    src_any: bool,
    src_groups: GroupBits,
    src_users: Vec<String>,
    src_tags: Vec<String>,
    src_nodes: Vec<String>,
    dst: Vec<(Selector, Vec<PortRange>)>,
}

impl Rule {
    #[inline]
    fn src_matches(
        &self,
        node: &NodeIdentity,
        untagged_user: Option<&str>,
        user_groups: GroupBits,
    ) -> bool {
        if self.src_any {
            return true;
        }
        if let Some(user) = untagged_user {
            if self.src_groups.intersects(user_groups) {
                return true;
            }
            if self.src_users.iter().any(|u| u == user) {
                return true;
            }
        } else if !self.src_tags.is_empty()
            && self.src_tags.iter().any(|tag| node.tags.iter().any(|own| own == tag))
        {
            return true;
        }
        !self.src_nodes.is_empty() && self.src_nodes.iter().any(|id| id == &node.id)
    }

    #[inline]
    fn dst_allows_any(
        &self,
        node: &NodeIdentity,
        untagged_user: Option<&str>,
        user_groups: GroupBits,
    ) -> bool {
        self.dst.iter().any(|(selector, ports)| {
            !ports.is_empty() && selector_matches(selector, node, untagged_user, user_groups)
        })
    }
}

#[inline]
fn selector_matches(
    selector: &Selector,
    node: &NodeIdentity,
    untagged_user: Option<&str>,
    user_groups: GroupBits,
) -> bool {
    match selector {
        Selector::Any => true,
        Selector::User(user) => untagged_user == Some(user.as_str()),
        Selector::Group(group) => untagged_user.is_some() && user_groups.contains(*group),
        Selector::Tag(tag) => node.tags.iter().any(|own| own == tag),
        Selector::Node(id) => node.id == *id,
    }
}

/// A parsed and validated policy.
#[derive(Clone, Debug)]
pub struct Policy {
    /// User id (without `user:` prefix) to bitmask of group indices.
    user_groups: HashMap<String, GroupBits>,
    /// Tag (with `tag:` prefix) to owner groups and users.
    tag_owners: HashMap<String, TagOwners>,
    rules: Vec<Rule>,
}

#[inline]
fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'@' | b'-'))
}

fn check_len(len: usize, what: &str) -> Result<(), PolicyError> {
    if len > MAX_LIST {
        return Err(error(format!("{what} has more than {MAX_LIST} entries")));
    }
    Ok(())
}

fn parse_port(text: &str) -> Result<u16, PolicyError> {
    match text.parse::<u16>() {
        Ok(0) | Err(_) => Err(error(format!("bad port `{text}` (1-65535)"))),
        Ok(port) => Ok(port),
    }
}

fn parse_port_part(part: &str) -> Result<PortRange, PolicyError> {
    match part.split_once('-') {
        Some((first, last)) => {
            let (first, last) = (parse_port(first)?, parse_port(last)?);
            if first > last {
                return Err(error(format!("bad port range `{part}`")));
            }
            Ok(PortRange { first, last })
        }
        None => {
            let port = parse_port(part)?;
            Ok(PortRange { first: port, last: port })
        }
    }
}

fn parse_ports(text: &str) -> Result<Vec<PortRange>, PolicyError> {
    if text == "*" {
        return Ok(vec![PortRange::ALL]);
    }
    if !text.as_bytes().contains(&b',') {
        return Ok(vec![parse_port_part(text)?]);
    }
    let count = text.bytes().filter(|&b| b == b',').count().saturating_add(1);
    let mut ranges = Vec::with_capacity(count);
    for part in text.split(',') {
        ranges.push(parse_port_part(part)?);
    }
    PortRange::normalize(&mut ranges);
    Ok(ranges)
}

impl Policy {
    /// Parse and validate a policy. Every reference must resolve: groups
    /// used anywhere must be defined, tags must have a `tagOwners` entry.
    pub fn parse(text: &str) -> Result<Self, PolicyError> {
        if text.len() > MAX_POLICY_BYTES {
            return Err(error("policy is larger than 256 KiB"));
        }
        let file: PolicyFile<'_> =
            serde_json::from_str(text).map_err(|parse| error(format!("policy JSON: {parse}")))?;
        check_len(file.acls.len(), "acls")?;
        if file.acls.len() > MAX_RULES {
            return Err(error(format!("more than {MAX_RULES} acls")));
        }

        check_len(file.groups.len(), "groups")?;
        let mut group_ids: HashMap<&str, usize> = HashMap::with_capacity(file.groups.len());
        let mut user_groups: HashMap<String, GroupBits> =
            HashMap::with_capacity(file.groups.len().saturating_mul(2));
        for (group_index, (name, members)) in file.groups.iter().enumerate() {
            let name_str = name.as_str();
            let bare = name_str
                .strip_prefix("group:")
                .ok_or_else(|| error(format!("group `{name_str}` must start with group:")))?;
            if !valid_name(bare) {
                return Err(error(format!("bad group name `{name_str}`")));
            }
            check_len(members.len(), name_str)?;
            for member in members {
                let member_str = member.as_str();
                let user =
                    member_str.strip_prefix("user:").filter(|user| valid_name(user)).ok_or_else(
                        || error(format!("{name_str}: member `{member_str}` must be user:<id>")),
                    )?;
                if let Some(bits) = user_groups.get_mut(user) {
                    bits.set(group_index);
                } else {
                    let mut bits = GroupBits::default();
                    bits.set(group_index);
                    user_groups.insert(user.to_owned(), bits);
                }
            }
            group_ids.insert(name_str, group_index);
        }

        check_len(file.tag_owners.len(), "tagOwners")?;
        let mut tag_owners: HashMap<String, TagOwners> =
            HashMap::with_capacity(file.tag_owners.len());
        for (tag, owners) in file.tag_owners {
            let tag_str = tag.as_str();
            let bare = tag_str
                .strip_prefix("tag:")
                .ok_or_else(|| error(format!("tag `{tag_str}` must start with tag:")))?;
            if !valid_name(bare) {
                return Err(error(format!("bad tag name `{tag_str}`")));
            }
            check_len(owners.len(), tag_str)?;
            let mut parsed = TagOwners::default();
            for owner in &owners {
                let owner_str = owner.as_str();
                match parse_selector(owner_str, &group_ids, &tag_owners)? {
                    Selector::User(user) => parsed.users.push(user),
                    Selector::Group(group) => parsed.groups.set(group),
                    _ => {
                        return Err(error(format!(
                            "{tag_str}: owner `{owner_str}` must be a user or group"
                        )));
                    }
                }
            }
            tag_owners.insert(tag.0.into_owned(), parsed);
        }

        let mut rules = Vec::with_capacity(file.acls.len());
        for rule in file.acls {
            let action = rule.action.as_str();
            if action != "accept" {
                return Err(error(format!("action must be `accept`, got `{action}`")));
            }
            check_len(rule.src.len(), "src")?;
            check_len(rule.dst.len(), "dst")?;
            let mut src_any = false;
            let mut src_groups = GroupBits::default();
            let mut src_users = Vec::new();
            let mut src_tags = Vec::new();
            let mut src_nodes = Vec::new();
            for text in &rule.src {
                match parse_selector(text.as_str(), &group_ids, &tag_owners)? {
                    Selector::Any => src_any = true,
                    Selector::Group(group) => src_groups.set(group),
                    Selector::User(user) => src_users.push(user),
                    Selector::Tag(tag) => src_tags.push(tag),
                    Selector::Node(id) => src_nodes.push(id),
                }
            }
            let mut dst = Vec::with_capacity(rule.dst.len());
            for text in &rule.dst {
                let dst_str = text.as_str();
                let (selector, ports) = dst_str
                    .rsplit_once(':')
                    .filter(|(selector, _)| *selector == "*" || selector.contains(':'))
                    .ok_or_else(|| {
                        error(format!("dst `{dst_str}` needs a port list (`{dst_str}:*`)"))
                    })?;
                dst.push((parse_selector(selector, &group_ids, &tag_owners)?, parse_ports(ports)?));
            }
            rules.push(Rule { src_any, src_groups, src_users, src_tags, src_nodes, dst });
        }
        Ok(Self { user_groups, tag_owners, rules })
    }

    #[inline]
    fn resolve_user<'a>(&self, node: &'a NodeIdentity) -> (Option<&'a str>, GroupBits) {
        if node.tags.is_empty()
            && let Some(user) = node.user.as_deref()
        {
            let groups = self.user_groups.get(user).copied().unwrap_or_default();
            return (Some(user), groups);
        }
        (None, GroupBits::default())
    }

    /// Ports on `target` that `source` may open, normalized; empty = none.
    pub fn allowed_ports(&self, source: &NodeIdentity, target: &NodeIdentity) -> Vec<PortRange> {
        if source.id == target.id || self.rules.is_empty() {
            return Vec::new();
        }
        let (src_user, src_groups) = self.resolve_user(source);
        let (dst_user, dst_groups) = self.resolve_user(target);
        let mut ports = Vec::new();
        let mut matched_entries = 0usize;
        for rule in &self.rules {
            if !rule.src_matches(source, src_user, src_groups) {
                continue;
            }
            for (selector, rule_ports) in &rule.dst {
                if selector_matches(selector, target, dst_user, dst_groups) {
                    ports.extend_from_slice(rule_ports);
                    matched_entries = matched_entries.saturating_add(1);
                }
            }
        }
        if matched_entries > 1 {
            PortRange::normalize(&mut ports);
        }
        ports
    }

    /// For each node that may open connections to `target`, the ports.
    pub fn inbound_for(
        &self,
        target: &NodeIdentity,
        nodes: &[NodeIdentity],
    ) -> BTreeMap<String, Vec<PortRange>> {
        if self.rules.is_empty() || nodes.is_empty() {
            return BTreeMap::new();
        }
        let (dst_user, dst_groups) = self.resolve_user(target);
        // Pre-filter rules that match `target` as a destination once across all nodes.
        let mut matching_rules: Vec<(&Rule, Vec<PortRange>)> = Vec::new();
        for rule in &self.rules {
            let mut rule_ports = Vec::new();
            let mut matched = 0usize;
            for (selector, ports) in &rule.dst {
                if selector_matches(selector, target, dst_user, dst_groups) {
                    rule_ports.extend_from_slice(ports);
                    matched = matched.saturating_add(1);
                }
            }
            if !rule_ports.is_empty() {
                if matched > 1 {
                    PortRange::normalize(&mut rule_ports);
                }
                matching_rules.push((rule, rule_ports));
            }
        }
        if matching_rules.is_empty() {
            return BTreeMap::new();
        }

        let mut inbound = BTreeMap::new();
        for source in nodes {
            if source.id == target.id {
                continue;
            }
            let (src_user, src_groups) = self.resolve_user(source);
            let mut ports = Vec::new();
            let mut matched_rules = 0usize;
            for (rule, rule_ports) in &matching_rules {
                if rule.src_matches(source, src_user, src_groups) {
                    ports.extend_from_slice(rule_ports);
                    matched_rules = matched_rules.saturating_add(1);
                }
            }
            if !ports.is_empty() {
                if matched_rules > 1 {
                    PortRange::normalize(&mut ports);
                }
                inbound.insert(source.id.clone(), ports);
            }
        }
        inbound
    }

    /// Nodes `target` needs a WireGuard session with: those it may reach and
    /// those that may reach it.
    pub fn peers_of(&self, target: &NodeIdentity, nodes: &[NodeIdentity]) -> BTreeSet<String> {
        if self.rules.is_empty() || nodes.is_empty() {
            return BTreeSet::new();
        }
        let (target_user, target_groups) = self.resolve_user(target);
        let mut target_as_dst: Vec<&Rule> = Vec::new();
        let mut target_as_src: Vec<&Rule> = Vec::new();
        for rule in &self.rules {
            if rule.dst_allows_any(target, target_user, target_groups) {
                target_as_dst.push(rule);
            }
            if rule.src_matches(target, target_user, target_groups) {
                target_as_src.push(rule);
            }
        }
        if target_as_dst.is_empty() && target_as_src.is_empty() {
            return BTreeSet::new();
        }

        let mut peers = BTreeSet::new();
        for other in nodes {
            if other.id == target.id {
                continue;
            }
            let (other_user, other_groups) = self.resolve_user(other);
            let allowed =
                target_as_dst.iter().any(|rule| rule.src_matches(other, other_user, other_groups))
                    || target_as_src
                        .iter()
                        .any(|rule| rule.dst_allows_any(other, other_user, other_groups));
            if allowed {
                peers.insert(other.id.clone());
            }
        }
        peers
    }

    pub fn has_tag(&self, tag: &str) -> bool {
        self.tag_owners.contains_key(tag)
    }

    /// Whether `user` may mint keys for (and so own devices with) `tag`.
    pub fn may_own_tag(&self, user: &str, tag: &str) -> bool {
        let Some(owners) = self.tag_owners.get(tag) else { return false };
        if owners.users.iter().any(|owner| owner == user) {
            return true;
        }
        self.user_groups.get(user).is_some_and(|groups| owners.groups.intersects(*groups))
    }
}

fn parse_selector(
    text: &str,
    group_ids: &HashMap<&str, usize>,
    tag_owners: &HashMap<String, TagOwners>,
) -> Result<Selector, PolicyError> {
    if text == "*" {
        return Ok(Selector::Any);
    }
    let (kind, name) =
        text.split_once(':').ok_or_else(|| error(format!("unknown selector `{text}`")))?;
    if !valid_name(name) {
        return Err(error(format!("bad name in selector `{text}`")));
    }
    match kind {
        "user" => Ok(Selector::User(name.to_owned())),
        "group" => group_ids
            .get(text)
            .copied()
            .map(Selector::Group)
            .ok_or_else(|| error(format!("undefined group `{text}`"))),
        "tag" if tag_owners.contains_key(text) => Ok(Selector::Tag(text.to_owned())),
        "tag" => Err(error(format!("tag `{text}` has no tagOwners entry"))),
        "node" => Ok(Selector::Node(name.to_owned())),
        _ => Err(error(format!("unknown selector `{text}`"))),
    }
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;

    #[test]
    fn normalize_handles_boundary_adjacent_and_overlapping_ranges() {
        let mut empty: Vec<PortRange> = Vec::new();
        PortRange::normalize(&mut empty);
        assert!(empty.is_empty());

        let mut single = vec![PortRange { first: 22, last: 22 }];
        PortRange::normalize(&mut single);
        assert_eq!(single, vec![PortRange { first: 22, last: 22 }]);

        let mut ranges = vec![
            PortRange { first: 65535, last: 65535 },
            PortRange { first: 65534, last: 65534 },
            PortRange { first: 100, last: 200 },
            PortRange { first: 50, last: 101 },
            PortRange { first: 1, last: 10 },
            PortRange { first: 11, last: 20 },
            PortRange { first: 50, last: 101 },
        ];
        PortRange::normalize(&mut ranges);
        assert_eq!(
            ranges,
            vec![
                PortRange { first: 1, last: 20 },
                PortRange { first: 50, last: 200 },
                PortRange { first: 65534, last: 65535 },
            ]
        );
    }

    #[test]
    fn group_bits_cover_all_256_groups_and_escaped_json_strings() {
        let mut groups = String::new();
        for i in 0..200 {
            if i > 0 {
                groups.push(',');
            }
            if i == 199 {
                groups.push_str(r#""group:\u0067199":["user:deep"]"#);
            } else {
                groups.push_str(&format!("\"group:g{i}\":[\"user:u{i}\"]"));
            }
        }
        let json = format!(
            "{{\"groups\":{{{groups}}},\"tagOwners\":{{\"tag:high\":[\"group:g199\"]}},\"acls\":[{{\"action\":\"accept\",\"src\":[\"group:g199\"],\"dst\":[\"tag:high:22,80-90,85-100\"]}}]}}"
        );
        let policy = Policy::parse(&json).expect("200-group policy parses");
        assert!(policy.may_own_tag("deep", "tag:high"));
        assert!(!policy.may_own_tag("u0", "tag:high"));

        let nodes = vec![
            NodeIdentity { id: "src-deep".into(), user: Some("deep".into()), tags: vec![] },
            NodeIdentity { id: "src-u0".into(), user: Some("u0".into()), tags: vec![] },
            NodeIdentity { id: "dst-high".into(), user: None, tags: vec!["tag:high".into()] },
        ];
        let expected = vec![PortRange { first: 22, last: 22 }, PortRange { first: 80, last: 100 }];
        assert_eq!(policy.allowed_ports(&nodes[0], &nodes[2]), expected);
        assert!(policy.allowed_ports(&nodes[1], &nodes[2]).is_empty());
        let inbound = policy.inbound_for(&nodes[2], &nodes);
        assert_eq!(inbound.len(), 1);
        assert_eq!(inbound.get("src-deep"), Some(&expected));
        assert_eq!(
            policy.peers_of(&nodes[0], &nodes).into_iter().collect::<Vec<_>>(),
            vec!["dst-high"]
        );
        assert_eq!(
            policy.peers_of(&nodes[2], &nodes).into_iter().collect::<Vec<_>>(),
            vec!["src-deep"]
        );
    }
}
