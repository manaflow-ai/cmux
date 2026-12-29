//! Old against new, in both directions, for every cmux wire protocol: acpmux (JSON-RPC between
//! the app, the phone and acpmux peers), cmux-mobile-link (the phone link) and cmux-remote (the
//! daemon carrier).
//!
//! Leo, 2026-11-24: "of course acpmux/cmux protocols need to be able to work in lockstep with
//! these and improve ever further". A transport change ships to one end before the other (a
//! NIGHTLY Mac with last week's phone, a peer that has not updated), so every message one side
//! starts sending must be one the other side asked for.
//!
//! Three pieces:
//!
//! - A [`Manifest`] per protocol, committed at `cmux-tui/spec/wire/<protocol>.json` and printed by
//!   the protocol's own crate from its registries (a snapshot test keeps it current). It names every
//!   wire name the protocol speaks ([`WireName`] forms: `method:`, `notify:`, `param:`, `field:`,
//!   `frame:`, `service:`, `control:`, `event:`) and which capability gates each one. Names that
//!   predate capability gating are `legacy`.
//! - [`check`]: the base revision's manifest against the head's. A name the head adds must sit under
//!   a capability the base did not have (so an old peer never advertises it and a new sender never
//!   sends it there); a capability's contract never changes under the same id; a capability, legacy
//!   name or hard version the base had never disappears unless the head retires it with a reason.
//!   `wire-lockstep-check` runs it in CI against the PR's base (`git show BASE:path`).
//! - [`OldPeer`] and [`Tap`]: the run-time half. A protocol's lockstep test drives its new code
//!   against a peer that knows only the base manifest (advertises only the base capabilities and
//!   refuses any other name as the old build would), records every name each side put on the wire,
//!   and fails on a one-sided message: a name sent to a peer that never said it knows it, or a name
//!   sent that the manifest does not declare at all.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

/// The manifest format this crate reads and writes.
pub const FORMAT: u32 = 1;

/// The name kinds a manifest may hold, as the prefix before `:`.
pub const KINDS: &[&str] =
    &["method", "notify", "param", "field", "frame", "service", "control", "event", "header"];

#[inline]
fn is_known_kind(kind: &str) -> bool {
    matches!(
        kind,
        "method"
            | "notify"
            | "param"
            | "field"
            | "frame"
            | "service"
            | "control"
            | "event"
            | "header"
    )
}

/// Borrowed numbering space (`kind` or `kind:space`), ordered byte-identically to its owned form.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct SpaceKey<'a> {
    kind: &'a str,
    space: Option<&'a str>,
}

impl Ord for SpaceKey<'_> {
    fn cmp(&self, other: &Self) -> Ordering {
        if self.kind == other.kind {
            return self.space.cmp(&other.space);
        }
        let a = self
            .kind
            .bytes()
            .chain(self.space.into_iter().flat_map(|s| std::iter::once(b':').chain(s.bytes())));
        let b = other
            .kind
            .bytes()
            .chain(other.space.into_iter().flat_map(|s| std::iter::once(b':').chain(s.bytes())));
        a.cmp(b)
    }
}

impl PartialOrd for SpaceKey<'_> {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl fmt::Display for SpaceKey<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.space {
            Some(space) => write!(f, "{}:{space}", self.kind),
            None => f.write_str(self.kind),
        }
    }
}

type BorrowedCodes<'a> = BTreeMap<SpaceKey<'a>, BTreeMap<u64, BTreeSet<&'a str>>>;

/// One wire name, `kind:rest` (for example `method:_acpmux/usage`, `param:_acpmux/kill#ifIdle`,
/// `frame:deflated-data=5`, `service:_link.park`).
pub type WireName = String;

/// What one protocol speaks, at one revision.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
// skew: strict: a committed spec/wire manifest read by this repo's own checks, never a peer's message.
#[serde(deny_unknown_fields)]
pub struct Manifest {
    /// `acpmux`, `mobile-link` or `cmux-remote`.
    pub protocol: String,
    /// [`FORMAT`].
    pub format: u32,
    /// Where the capabilities are exchanged, for a reader (`initialize _meta.acpmux.capabilities`).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub negotiated_in: String,
    /// Names spoken unconditionally because they predate capability gating. Never grows.
    #[serde(default)]
    pub legacy: BTreeSet<WireName>,
    /// Capability id to the names it gates. An id names one contract: its set never changes.
    #[serde(default)]
    pub capabilities: BTreeMap<String, BTreeSet<WireName>>,
    /// Hard version numbers on the wire (a frame header byte), by name.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub versions: BTreeMap<String, u32>,
    /// For each hard version, every value this build still decodes (must include the base's).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub accepts: BTreeMap<String, BTreeSet<u32>>,
    /// Capability ids and legacy names this revision stopped serving on purpose, with the reason
    /// and the date (old peers that still use them get the refusal the reason names).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub retired: BTreeMap<String, String>,
}

impl Manifest {
    pub fn new(protocol: &str, negotiated_in: &str) -> Self {
        Self {
            protocol: protocol.to_owned(),
            format: FORMAT,
            negotiated_in: negotiated_in.to_owned(),
            ..Self::default()
        }
    }

    fn all_names(&self) -> impl Iterator<Item = &str> {
        self.legacy.iter().chain(self.capabilities.values().flatten()).map(String::as_str)
    }

    fn name_capacity_hint(&self) -> usize {
        self.capabilities
            .values()
            .fold(self.legacy.len(), |acc, names| acc.saturating_add(names.len()))
    }

    fn is_gated(&self, name: &str) -> bool {
        self.capabilities.values().any(|names| names.contains(name))
    }

    /// Every name this revision speaks, gated or not.
    pub fn names(&self) -> BTreeSet<&str> {
        self.all_names().collect()
    }

    /// The capabilities that gate `name` (empty for a legacy or unknown name).
    pub fn gates(&self, name: &str) -> Vec<&str> {
        self.capabilities
            .iter()
            .filter(|(_, names)| names.contains(name))
            .map(|(id, _)| id.as_str())
            .collect()
    }

    fn codes_borrowed(&self) -> BorrowedCodes<'_> {
        codes_from_names(self.all_names())
    }

    /// Every wire number this revision assigns, by numbering space: a name `kind:label=N` puts N
    /// in space `kind`, and `kind:space/label=N` in `kind:space` (cmux-remote's flag bits and its
    /// lanes are both frames but count separately). Each number maps to every label that claims it.
    pub fn codes(&self) -> BTreeMap<String, BTreeMap<u64, BTreeSet<String>>> {
        let mut codes: BTreeMap<String, BTreeMap<u64, BTreeSet<String>>> = BTreeMap::new();
        for name in self.all_names() {
            if let Some((space, label, number)) = split_code_borrowed(name) {
                codes
                    .entry(space.to_string())
                    .or_default()
                    .entry(number)
                    .or_default()
                    .insert(label.to_owned());
            }
        }
        codes
    }

    /// Parses a committed manifest.
    pub fn from_json(text: &str) -> Result<Self, String> {
        let manifest: Self = serde_json::from_str(text).map_err(|e| e.to_string())?;
        if manifest.format != FORMAT {
            return Err(format!("manifest format {} (this build reads {FORMAT})", manifest.format));
        }
        Ok(manifest)
    }

    /// The committed form: sorted, two-space pretty JSON with a trailing newline, so a snapshot
    /// test compares bytes.
    pub fn to_json(&self) -> String {
        let mut text = serde_json::to_string_pretty(self).unwrap_or_default();
        text.push('\n');
        text
    }

    fn validate_and_codes(&self) -> (Vec<String>, BorrowedCodes<'_>) {
        let mut bad_names: BTreeSet<&str> = BTreeSet::new();
        let mut codes: BorrowedCodes<'_> = BTreeMap::new();
        for name in self.all_names() {
            let kind = name.split_once(':').map(|(kind, _)| kind);
            if !kind.is_some_and(is_known_kind) {
                bad_names.insert(name);
            }
            if let Some((space, label, number)) = split_code_borrowed(name) {
                codes.entry(space).or_default().entry(number).or_default().insert(label);
            }
        }
        let mut errors = Vec::new();
        for name in bad_names {
            errors.push(format!("{name}: not `kind:name` with kind one of {KINDS:?}"));
        }
        for (id, cap_names) in &self.capabilities {
            if cap_names.is_empty() {
                errors.push(format!("capability {id} gates no wire name"));
            }
        }
        for (space, numbers) in &codes {
            for (number, labels) in numbers {
                if labels.len() > 1 {
                    let joined = join_strs(labels.iter().copied(), " and ");
                    errors.push(format!(
                        "{space} {number} is claimed by {joined}: two kinds or tags share a number, so a peer decodes one as the other"
                    ));
                }
            }
        }
        for (key, version) in &self.versions {
            if let Some(accepts) = self.accepts.get(key)
                && !accepts.contains(version)
            {
                errors.push(format!("{key}: accepts {accepts:?} lacks the current {version}"));
            }
        }
        (errors, codes)
    }

    /// Shape errors a protocol's snapshot test should fail on: a name of an unknown kind, an empty
    /// capability, an accepted-version list without the current version.
    pub fn validate(&self) -> Vec<String> {
        self.validate_and_codes().0
    }
}

fn codes_from_names<'a>(names: impl Iterator<Item = &'a str>) -> BorrowedCodes<'a> {
    let mut codes: BorrowedCodes<'a> = BTreeMap::new();
    for name in names {
        if let Some((space, label, number)) = split_code_borrowed(name) {
            codes.entry(space).or_default().entry(number).or_default().insert(label);
        }
    }
    codes
}

fn join_strs<'a>(mut iter: impl Iterator<Item = &'a str>, sep: &str) -> String {
    let mut out = String::new();
    if let Some(first) = iter.next() {
        out.push_str(first);
        for item in iter {
            out.push_str(sep);
            out.push_str(item);
        }
    }
    out
}

/// `kind:space/label=N` as (`kind:space`, `label`, N); `kind:label=N` as (`kind`, `label`, N).
/// None for a name with no number.
fn split_code_borrowed(name: &str) -> Option<(SpaceKey<'_>, &str, u64)> {
    if !name.as_bytes().contains(&b'=') {
        return None;
    }
    let (kind, rest) = name.split_once(':')?;
    let (label, number) = rest.rsplit_once('=')?;
    let number = number.parse().ok()?;
    Some(match label.split_once('/') {
        Some((space, label)) => (SpaceKey { kind, space: Some(space) }, label, number),
        None => (SpaceKey { kind, space: None }, label, number),
    })
}

/// One way a head revision would break an old peer, or an old peer would break it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Finding {
    pub protocol: String,
    pub rule: Rule,
    pub subject: String,
    pub detail: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Rule {
    /// A new name is not behind a capability the base lacked: the new side sends it to old peers.
    UngatedName,
    /// The legacy (ungated) set grew.
    LegacyGrew,
    /// A capability id kept its name but changed what it gates.
    ContractChanged,
    /// A capability the base served is gone, unretired.
    CapabilityDropped,
    /// A legacy name the base spoke is gone, unretired.
    LegacyDropped,
    /// A hard version moved and the head no longer decodes the base's value.
    VersionBroken,
    /// A wire number the base gave one kind or tag now names another, or a kind's number moved.
    CodeChanged,
    /// Two revisions (the head and another open change) each claim the same new wire number.
    CodeCollision,
    /// The manifest itself is malformed (two names sharing a wire number among them).
    Malformed,
}

impl Rule {
    pub fn label(self) -> &'static str {
        match self {
            Self::UngatedName => "ungated-name",
            Self::LegacyGrew => "legacy-grew",
            Self::ContractChanged => "contract-changed",
            Self::CapabilityDropped => "capability-dropped",
            Self::LegacyDropped => "legacy-dropped",
            Self::VersionBroken => "version-broken",
            Self::CodeChanged => "code-changed",
            Self::CodeCollision => "code-collision",
            Self::Malformed => "malformed",
        }
    }

    /// How to fix it, for the CI message.
    pub fn fix(self) -> &'static str {
        match self {
            Self::UngatedName => {
                "put it under a new capability id (`-v1`, or `-v2` of a changed one), advertise that id in the handshake, and send the name only to a peer that listed the id"
            }
            Self::LegacyGrew => "a new name is never legacy: gate it under a new capability id",
            Self::ContractChanged => {
                "an id names one contract: leave the old id's set as it was and add a new id (`-v2`) for the new set"
            }
            Self::CapabilityDropped | Self::LegacyDropped => {
                "keep serving it while old peers exist, or add it to `retired` with the reason and date"
            }
            Self::VersionBroken => {
                "keep decoding the old version (list it in `accepts`) and pick the version per peer in the handshake"
            }
            Self::CodeChanged => {
                "a number on the wire keeps its meaning forever: give the new kind or tag an unused number and keep the old one's"
            }
            Self::CodeCollision => {
                "agree the numbering with the other change: one of them takes the next unused number before either lands"
            }
            Self::Malformed => "fix the manifest's shape (see the detail)",
        }
    }
}

impl fmt::Display for Finding {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{} {}: {}: {} (fix: {})",
            self.protocol,
            self.rule.label(),
            self.subject,
            self.detail,
            self.rule.fix()
        )
    }
}

/// The base revision's manifest against the head's. `base` is `None` when the base has no
/// manifest yet (the first revision that records one): nothing to compare, so no findings.
pub fn check(base: Option<&Manifest>, head: &Manifest) -> Vec<Finding> {
    let protocol = &head.protocol;
    let finding = |rule, subject: String, detail: String| Finding {
        protocol: protocol.clone(),
        rule,
        subject,
        detail,
    };
    let (validation_errors, head_codes) = head.validate_and_codes();
    let mut findings: Vec<Finding> = validation_errors
        .into_iter()
        .map(|e| finding(Rule::Malformed, "manifest".to_owned(), e))
        .collect();
    let Some(base) = base else { return findings };

    // Only names newly added to `legacy` or to an existing capability can be ungated; names
    // under a newly introduced capability are already gated by it, and names unchanged from
    // `base` are already known to old peers.
    let mut ungated_candidates: BTreeSet<&str> = BTreeSet::new();
    for name in head.legacy.difference(&base.legacy) {
        ungated_candidates.insert(name.as_str());
    }
    let mut contract_and_drop_findings: Vec<Finding> = Vec::new();
    for (id, names) in &base.capabilities {
        match head.capabilities.get(id) {
            Some(head_cap_names) if head_cap_names != names => {
                let mut added = Vec::new();
                for name in head_cap_names.difference(names) {
                    ungated_candidates.insert(name.as_str());
                    added.push(name);
                }
                let removed: Vec<_> = names.difference(head_cap_names).collect();
                contract_and_drop_findings.push(finding(
                    Rule::ContractChanged,
                    id.clone(),
                    format!("added {added:?}, removed {removed:?}"),
                ));
            }
            Some(_) => {}
            None if head.retired.contains_key(id) => {}
            None => contract_and_drop_findings.push(finding(
                Rule::CapabilityDropped,
                id.clone(),
                "old peers that rely on it lose it".to_owned(),
            )),
        }
    }

    if !ungated_candidates.is_empty() {
        let mut base_names: HashSet<&str> = HashSet::with_capacity(base.name_capacity_hint());
        base_names.extend(base.all_names());
        let new_cap_sets: Vec<&BTreeSet<WireName>> = head
            .capabilities
            .iter()
            .filter(|(id, _)| !base.capabilities.contains_key(*id))
            .map(|(_, names)| names)
            .collect();
        for name in ungated_candidates {
            if base_names.contains(name) {
                continue;
            }
            if !new_cap_sets.iter().any(|names| names.contains(name)) {
                let gates = head.gates(name);
                let why = if gates.is_empty() {
                    "added with no capability".to_owned()
                } else {
                    format!("added under {} which old peers already advertise", gates.join(", "))
                };
                findings.push(finding(Rule::UngatedName, name.to_owned(), why));
            }
        }
    }
    for name in head.legacy.difference(&base.legacy) {
        findings.push(finding(
            Rule::LegacyGrew,
            name.clone(),
            "legacy names are the ones that predate gating".to_owned(),
        ));
    }
    findings.extend(contract_and_drop_findings);
    for name in &base.legacy {
        if !head.legacy.contains(name) && !head.retired.contains_key(name) && !head.is_gated(name) {
            findings.push(finding(
                Rule::LegacyDropped,
                name.clone(),
                "old peers still send or expect it".to_owned(),
            ));
        }
    }
    for (key, base_version) in &base.versions {
        let Some(head_version) = head.versions.get(key) else {
            findings.push(finding(
                Rule::VersionBroken,
                key.clone(),
                "the version is gone".to_owned(),
            ));
            continue;
        };
        if head_version == base_version {
            continue;
        }
        let decodes_old = head.accepts.get(key).is_some_and(|a| a.contains(base_version));
        if !decodes_old {
            findings.push(finding(
                Rule::VersionBroken,
                key.clone(),
                format!("{base_version} -> {head_version}: an old peer's frames no longer decode"),
            ));
        }
    }
    for (space, numbers) in base.codes_borrowed() {
        let head_numbers = head_codes.get(&space);
        let head_label_nums: HashMap<&str, (u64, Option<u64>)> = match head_numbers {
            Some(hn) => {
                let mut map: HashMap<&str, (u64, Option<u64>)> = HashMap::with_capacity(hn.len());
                for (&n, labels) in hn {
                    for &lbl in labels {
                        map.entry(lbl)
                            .and_modify(|(_, second)| {
                                if second.is_none() {
                                    *second = Some(n);
                                }
                            })
                            .or_insert((n, None));
                    }
                }
                map
            }
            None => HashMap::new(),
        };
        for (number, labels) in &numbers {
            let now = head_numbers.and_then(|n| n.get(number));
            for &label in labels {
                if let Some(now) = now
                    && !now.contains(label)
                {
                    findings.push(finding(
                        Rule::CodeChanged,
                        format!("{space} {number}"),
                        format!("was {label}, now {}", join_strs(now.iter().copied(), ", ")),
                    ));
                }
                let moved = head_label_nums.get(label).and_then(|&(first, second)| {
                    if first != *number { Some(first) } else { second }
                });
                if let Some(to) = moved {
                    findings.push(finding(
                        Rule::CodeChanged,
                        format!("{space} {label}"),
                        format!(
                            "{number} -> {to}: an old peer reads it as whatever {number} means to it"
                        ),
                    ));
                }
            }
        }
    }
    findings
}

/// Two revisions built on the same base (`head` and `other`, another open change) against each
/// other: every wire number both newly claim for different kinds or tags, which each passes alone
/// and the second to land breaks (two drafts both defining frame kind 4). `base` None: every number
/// is new.
pub fn collisions(
    base: Option<&Manifest>,
    head: &Manifest,
    other: &Manifest,
    other_name: &str,
) -> Vec<Finding> {
    let base_codes = base.map(Manifest::codes_borrowed).unwrap_or_default();
    fn fresh<'a>(
        base_codes: &BorrowedCodes<'_>,
        m: &'a Manifest,
    ) -> BTreeMap<(SpaceKey<'a>, u64), BTreeSet<&'a str>> {
        let mut out = BTreeMap::new();
        for (space, numbers) in m.codes_borrowed() {
            let base_space = base_codes.get(&space);
            for (number, labels) in numbers {
                let old = base_space.and_then(|n| n.get(&number));
                let new: BTreeSet<&'a str> =
                    labels.into_iter().filter(|l| !old.is_some_and(|o| o.contains(l))).collect();
                if !new.is_empty() {
                    out.insert((space, number), new);
                }
            }
        }
        out
    }
    let theirs = fresh(&base_codes, other);
    let mut findings = Vec::new();
    for ((space, number), ours) in fresh(&base_codes, head) {
        if let Some(them) = theirs.get(&(space, number))
            && ours != *them
        {
            findings.push(Finding {
                protocol: head.protocol.clone(),
                rule: Rule::CodeCollision,
                subject: format!("{space} {number}"),
                detail: format!(
                    "this change claims it for {}, {other_name} for {}",
                    join_strs(ours.iter().copied(), ", "),
                    join_strs(them.iter().copied(), ", ")
                ),
            });
        }
    }
    findings
}

/// A peer that knows only an older manifest: what it advertises and what it would refuse.
#[derive(Clone, Debug)]
pub struct OldPeer {
    manifest: Manifest,
    names: HashSet<String>,
}

impl OldPeer {
    pub fn new(manifest: Manifest) -> Self {
        let mut names = HashSet::with_capacity(manifest.name_capacity_hint());
        for name in manifest.all_names() {
            names.insert(name.to_owned());
        }
        Self { manifest, names }
    }

    pub fn manifest(&self) -> &Manifest {
        &self.manifest
    }

    /// The capability ids it would advertise in the handshake.
    pub fn advertises(&self) -> Vec<&str> {
        self.manifest.capabilities.keys().map(String::as_str).collect()
    }

    /// Whether it would understand `name`.
    pub fn knows(&self, name: &str) -> bool {
        self.names.contains(name)
    }

    /// Whether it advertises `capability`.
    pub fn lists(&self, capability: &str) -> bool {
        self.manifest.capabilities.contains_key(capability)
    }
}

/// Which way a message went.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Dir {
    /// From the side under test (the new build) to its peer.
    Sent,
    /// From the peer to the side under test.
    Received,
}

/// Every wire name each side put on the wire in one run, and every name a side refused.
#[derive(Debug, Default)]
pub struct Tap {
    seen: Mutex<BTreeSet<(Dir, String)>>,
    refused: Mutex<BTreeSet<(Dir, String)>>,
}

impl Tap {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&self, dir: Dir, name: impl Into<String>) {
        if let Ok(mut seen) = self.seen.lock() {
            seen.insert((dir, name.into()));
        }
    }

    /// The receiving side did not know `name` (an `unknown method`, `unknown frame type`,
    /// `unknown_service` answer, or a dropped link).
    pub fn refused(&self, dir: Dir, name: impl Into<String>) {
        if let Ok(mut refused) = self.refused.lock() {
            refused.insert((dir, name.into()));
        }
    }

    pub fn seen(&self) -> BTreeSet<(Dir, String)> {
        self.seen.lock().map(|s| s.clone()).unwrap_or_default()
    }

    /// The one-sided messages of a run between the new build (`head`) and an old peer:
    /// - a name either side put on the wire that `head` does not declare (the manifest is
    ///   incomplete, so the static check cannot see it);
    /// - a name the new side sent that the old peer does not know;
    /// - a name either side refused.
    pub fn one_sided(&self, head: &Manifest, old: &OldPeer) -> Vec<String> {
        let mut cap_declared: Option<HashSet<&str>> = None;
        let mut problems = Vec::new();
        let mut advertised: Option<Vec<&str>> = None;
        if let Ok(seen) = self.seen.lock() {
            for (dir, name) in seen.iter() {
                let known_in_head = head.legacy.contains(name.as_str()) || {
                    let set = cap_declared.get_or_insert_with(|| {
                        let cap = head
                            .capabilities
                            .values()
                            .fold(0usize, |acc, s| acc.saturating_add(s.len()));
                        let mut set = HashSet::with_capacity(cap);
                        for cap_name in head.capabilities.values().flatten() {
                            set.insert(cap_name.as_str());
                        }
                        set
                    });
                    set.contains(name.as_str())
                };
                if !known_in_head {
                    problems.push(format!(
                        "{dir:?} {name}: on the wire but not in the {} manifest",
                        head.protocol
                    ));
                }
                if *dir == Dir::Sent && !old.knows(name) {
                    let gates = head.gates(name);
                    let adv = advertised.get_or_insert_with(|| old.advertises());
                    problems.push(format!(
                        "Sent {name} to an old peer that does not know it (gated by {gates:?}; it advertised {adv:?})"
                    ));
                }
            }
        }
        if let Ok(refused) = self.refused.lock() {
            for (dir, name) in refused.iter() {
                problems.push(format!("{dir:?} {name}: refused by the receiver"));
            }
        }
        problems
    }

    /// Panics with every one-sided message, for a test.
    pub fn assert_lockstep(&self, head: &Manifest, old: &OldPeer) {
        let problems = self.one_sided(head, old);
        assert!(
            problems.is_empty(),
            "{} one-sided message(s) between the new {} and an old peer:\n  {}",
            problems.len(),
            head.protocol,
            problems.join("\n  ")
        );
    }
}

/// The base manifest for `protocol` a lockstep test runs against: `$CMUX_WIRE_BASE_DIR/<protocol>.json`
/// when CI wrote the PR base's manifests there (`wire-lockstep-check --export-base DIR`), else
/// `fallback` (the committed head manifest, which still catches undeclared names).
pub fn base_manifest(protocol: &str, fallback: &str) -> Result<Manifest, String> {
    if let Some(dir) = std::env::var_os("CMUX_WIRE_BASE_DIR") {
        let path = std::path::Path::new(&dir).join(format!("{protocol}.json"));
        match std::fs::read_to_string(&path) {
            // The base has a manifest: it must parse, or this run would compare head with itself.
            Ok(text) => {
                return Manifest::from_json(&text)
                    .map_err(|e| format!("{protocol} base manifest {}: {e}", path.display()));
            }
            // No file: the protocol is new at this revision, so the head is its own base.
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("{}: {e}", path.display())),
        }
    }
    Manifest::from_json(fallback).map_err(|e| format!("{protocol} manifest: {e}"))
}

/// One `red: ` line per entry only the code has (`+`) or only the committed file has (`-`):
/// `scripts/ci/new_red_only.sh` compares them with the base's, so a change answers for its own
/// entries and not for those the base already lacks.
fn stale_lines(protocol: &str, committed: &str, fresh: &str) -> Vec<String> {
    fn entries(text: &str) -> BTreeSet<&str> {
        text.lines().map(|line| line.trim().trim_end_matches(',')).collect()
    }
    let (old, new) = (entries(committed), entries(fresh));
    let mut lines: Vec<String> = new
        .difference(&old)
        .map(|entry| format!("red: spec/wire/{protocol}.json: +{entry}"))
        .chain(old.difference(&new).map(|e| format!("red: spec/wire/{protocol}.json: -{e}")))
        .collect();
    if lines.is_empty() {
        lines.push(format!("red: spec/wire/{protocol}.json: the entries moved"));
    }
    lines
}

/// Compares a protocol's generated manifest with its committed file; with
/// `CMUX_UPDATE_WIRE_MANIFEST=1` rewrites the file instead. For a protocol crate's snapshot test:
/// `assert_manifest_current(..).unwrap()` there.
pub fn assert_manifest_current(
    generated: &Manifest,
    committed_path: &std::path::Path,
) -> Result<(), String> {
    let errors = generated.validate();
    if !errors.is_empty() {
        return Err(format!("{} manifest: {}", generated.protocol, errors.join("; ")));
    }
    let fresh = generated.to_json();
    if std::env::var_os("CMUX_UPDATE_WIRE_MANIFEST").is_some() {
        return std::fs::write(committed_path, &fresh)
            .map_err(|e| format!("write {}: {e}", committed_path.display()));
    }
    let committed = std::fs::read_to_string(committed_path).unwrap_or_default();
    if committed != fresh {
        for line in stale_lines(&generated.protocol, &committed, &fresh) {
            eprintln!("{line}");
        }
        return Err(format!(
            "{} is stale: rerun this test with CMUX_UPDATE_WIRE_MANIFEST=1 and commit it\n----- generated -----\n{fresh}",
            committed_path.display()
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests;
