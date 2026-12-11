//! The Hosts section's plan (CmuxNextAgentLanes `HostsSidebar.swift`): which machine rows the
//! sidebar draws, what each row is titled, and the header's count.
//!
//! Every tagged DEV build that signs in joins the hub as a machine of its own, named
//! `<host name>-<build tag>` (acpmux `cloud_join::enroll::enroll_name`), and the hub keeps that row
//! after the build is gone. One Mac that ran many DEV builds therefore listed dozens of
//! `<host>-<tag>` rows, nearly all offline (Leo, 2026-12-11, about such a sidebar: "what is this
//! thing on lucas's sidebar? ... i dont think we want to show this potentially"). The plan:
//! - an offline build row folds into one "N offline builds" row (shown again on a click);
//! - a row named `<host>-<tag>` is titled by its tag, the full name in its tooltip;
//! - the header counts the live rows only.
//! This Mac, the app's linked machines (SSH, servers, Cloud) and every machine that joined under a
//! name of its own (a pair code, a join line) are kept, online or not.

use serde::{Deserialize, Serialize};

/// One machine row the app sends (a `MachineSectionRow` snapshot).
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HostRow {
    pub id: String,
    pub name: String,
    /// This Mac.
    pub is_local: bool,
    /// A machine that joined through the hub and that the app reaches through the mesh alone.
    pub mesh_only: bool,
    /// Connected or connecting.
    pub live: bool,
    /// The host name it reported at join (a joined machine's `hostname`).
    pub hostname: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HostsRequest {
    pub rows: Vec<HostRow>,
    /// This Mac's host name (any case, any domain): a row named `<it>-<tag>` is one of its builds.
    pub local_host: Option<String>,
    /// The person unfolded the offline builds.
    pub show_offline_builds: bool,
}

/// A row the sidebar draws.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShownHost {
    pub id: String,
    pub title: String,
    /// The full name when the title is shorter than it.
    pub tooltip: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostsPlan {
    /// The header's count: live rows (This Mac among them).
    pub live: usize,
    pub rows: Vec<ShownHost>,
    /// Offline build rows folded away (0: no fold row).
    pub offline_builds: usize,
}

/// A host name's first label, lowercased: what acpmux `pairing::host_label` names a join with.
pub fn host_label(host: &str) -> String {
    host.trim().split('.').next().unwrap_or_default().to_ascii_lowercase()
}

/// The tag of a row named `<label>-<tag>` for one of `labels`, else None.
fn build_tag<'a>(name: &'a str, labels: &[String]) -> Option<&'a str> {
    let lower = name.to_ascii_lowercase();
    labels.iter().filter(|label| !label.is_empty()).find_map(|label| {
        let rest = lower.strip_prefix(label.as_str())?.strip_prefix('-')?;
        (!rest.is_empty()).then(|| name.get(name.len() - rest.len()..)).flatten()
    })
}

/// `name`'s title and tooltip: a `<host>-<tag>` name of this Mac's (`local_host`) or of its own
/// `hostname` is titled by its tag, the full name in the tooltip; any other name is its own title.
pub fn title(name: &str, hostname: Option<&str>, local_host: Option<&str>) -> ShownHost {
    let labels: Vec<String> = hostname.into_iter().chain(local_host).map(host_label).collect();
    match build_tag(name, &labels) {
        Some(tag) => {
            ShownHost { id: String::new(), title: tag.to_owned(), tooltip: Some(name.to_owned()) }
        }
        None => ShownHost { id: String::new(), title: name.to_owned(), tooltip: None },
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TitleRequest {
    pub name: String,
    pub hostname: Option<String>,
    pub local_host: Option<String>,
}

/// The plan for `request`'s rows, in their order.
pub fn plan(request: &HostsRequest) -> HostsPlan {
    let local = request.local_host.as_deref().map(host_label);
    let mut rows = Vec::new();
    let mut live = 0;
    let mut offline_builds = 0;
    for row in &request.rows {
        let labels: Vec<String> =
            row.hostname.as_deref().map(host_label).into_iter().chain(local.clone()).collect();
        let tag = if row.is_local { None } else { build_tag(&row.name, &labels) };
        if row.live {
            live += 1;
        } else if row.mesh_only && tag.is_some() {
            offline_builds += 1;
            if !request.show_offline_builds {
                continue;
            }
        }
        let (title, tooltip) = match tag {
            Some(tag) => (tag.to_owned(), Some(row.name.clone())),
            None => (row.name.clone(), None),
        };
        rows.push(ShownHost { id: row.id.clone(), title, tooltip });
    }
    HostsPlan { live, rows, offline_builds }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn joined(id: &str, name: &str, live: bool) -> HostRow {
        HostRow {
            id: format!("joined:{id}"),
            name: name.into(),
            mesh_only: true,
            live,
            hostname: Some("Lucass-MacBook-Pro.local".into()),
            ..HostRow::default()
        }
    }

    fn this_mac() -> HostRow {
        HostRow {
            id: "local".into(),
            name: "This Mac".into(),
            is_local: true,
            live: true,
            ..HostRow::default()
        }
    }

    #[test]
    fn a_hundred_dev_build_joins_fold_to_the_live_ones() {
        let mut rows = vec![this_mac()];
        for i in 0..100 {
            rows.push(joined(&i.to_string(), &format!("lucass-macbook-pro-task{i}"), i < 2));
        }
        let request = HostsRequest {
            rows,
            local_host: Some("Lucass-MacBook-Pro.local".into()),
            ..Default::default()
        };
        let plan = plan(&request);
        assert_eq!(plan.live, 3);
        assert_eq!(plan.offline_builds, 98);
        let titles: Vec<_> = plan.rows.iter().map(|r| r.title.as_str()).collect();
        assert_eq!(titles, ["This Mac", "task0", "task1"]);
        assert_eq!(plan.rows[1].tooltip.as_deref(), Some("lucass-macbook-pro-task0"));
        let shown = super::plan(&HostsRequest { show_offline_builds: true, ..request });
        assert_eq!(shown.rows.len(), 101);
        assert_eq!(shown.offline_builds, 98);
    }

    #[test]
    fn hand_added_machines_stay_offline_or_not() {
        let mut pair = joined("p", "studio", false);
        pair.hostname = Some("studio".into());
        let ssh = HostRow { id: "ssh-1".into(), name: "linux-box".into(), ..HostRow::default() };
        // A manually added host joined by a line under its own host name.
        let mut line = joined("l", "ubuntu", false);
        line.hostname = Some("ubuntu".into());
        let request =
            HostsRequest { rows: vec![this_mac(), pair, ssh, line], ..Default::default() };
        let plan = plan(&request);
        assert_eq!(plan.offline_builds, 0);
        assert_eq!(plan.live, 1);
        let titles: Vec<_> = plan.rows.iter().map(|r| r.title.as_str()).collect();
        assert_eq!(titles, ["This Mac", "studio", "linux-box", "ubuntu"]);
        assert!(plan.rows.iter().all(|r| r.tooltip.is_none()));
    }

    #[test]
    fn another_macs_builds_title_by_their_own_host_name() {
        let mut other = joined("o", "leos-mini-review", false);
        other.hostname = Some("Leos-Mini".into());
        let request = HostsRequest {
            rows: vec![other],
            local_host: Some("lucass-macbook-pro".into()),
            ..Default::default()
        };
        let plan = plan(&request);
        assert_eq!(plan.offline_builds, 1);
        assert!(plan.rows.is_empty());
    }

    #[test]
    fn a_peer_title_is_its_tag() {
        let shown = title("lucass-macbook-pro-nat", None, Some("Lucass-MacBook-Pro.local"));
        assert_eq!(
            (shown.title.as_str(), shown.tooltip.as_deref()),
            ("nat", Some("lucass-macbook-pro-nat"))
        );
        let other = title("remote-tag", None, Some("Lucass-MacBook-Pro.local"));
        assert_eq!((other.title.as_str(), other.tooltip), ("remote-tag", None));
    }

    #[test]
    fn a_bare_host_name_is_not_a_build() {
        assert_eq!(build_tag("lucass-macbook-pro", &["lucass-macbook-pro".into()]), None);
        assert_eq!(build_tag("lucass-macbook-pro-", &["lucass-macbook-pro".into()]), None);
        assert_eq!(
            build_tag("Lucass-MacBook-Pro-Nat", &["lucass-macbook-pro".into()]),
            Some("Nat")
        );
    }
}
