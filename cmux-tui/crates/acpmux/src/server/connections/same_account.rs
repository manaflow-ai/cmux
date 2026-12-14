//! One Settings > Models row per real account (Leo, 2026-12-08: "how are we signing up how are we
//! deduplicating logins").
//!
//! One ChatGPT account reaches acpmux from several sources: the Codex CLI's login
//! (`codex-login`, `~/.codex/auth.json`), Sign in with ChatGPT (`chatgpt-plan`, the daemon's
//! store) and an added login (`subscription`, its own account home, named "ChatGPT 2" by the
//! picker's Add Account). One Claude account likewise comes from the Claude Code login and added
//! Claude logins. Each source is its own route, so the list used to show one row per source.
//!
//! Here rows are keyed by provider plus the account behind them (`Connection::account`: the
//! ChatGPT `chatgpt_account_id` with the user's `sub`, the Claude `accountUuid` with its
//! `organizationUuid`). Rows of one account fold into one, at the position of the first of them,
//! so the person's order holds. The row keeps the best credential (signed in and on, then one
//! that can serve Cloud, then the earlier); the others stay as routes and are named in
//! `merged_ids`, its fallbacks. Rows with no known account (API keys, a Claude Code token,
//! endpoints, CLI sign-ins acpmux does not read) are never merged.
//!
//! The merge happens on every read of the list, so routes saved before it (Leo's six rows) show
//! merged with no rewrite of the route files: nothing is deleted, and removing the row's route
//! shows the next source of that account.
//!
//! Names: a row whose name is one cmux generated ("ChatGPT (Codex CLI login)", "ChatGPT 2",
//! "Claude Code login") is named for its provider ("ChatGPT", "Claude"). Only when there are
//! really two accounts of one provider does a name carry more: the plan when the plans differ,
//! else a number in list order. A name the person typed stays.

use std::collections::HashMap;

use super::Connection;

/// The key of a ChatGPT sign-in: its ChatGPT account (workspace) and its user. A Team workspace
/// is shared by many users, and one user can belong to many workspaces, so both are needed.
pub(in crate::server) fn chatgpt_account(
    workspace: Option<&str>,
    sub: Option<&str>,
) -> Option<String> {
    let workspace = workspace.map(str::trim).filter(|w| !w.is_empty())?;
    let sub = sub.map(str::trim).filter(|s| !s.is_empty())?;
    Some(format!("{workspace}:{sub}"))
}

/// The rank a row's credential has as its account's row: higher is better.
fn rank(c: &Connection) -> (bool, bool) {
    (c.enabled && c.signed_in, c.can_serve_cloud)
}

/// Folds `other`'s source into `kept`, the row its account shows as.
fn absorb(kept: &mut Connection, other: Connection) {
    kept.merged_ids.push(other.id);
    kept.merged_ids.extend(other.merged_ids);
    for family in other.default_for {
        if !kept.default_for.contains(&family) {
            kept.default_for.push(family);
        }
    }
    for family in other.families {
        if !kept.families.contains(&family) {
            kept.families.push(family);
        }
    }
    if kept.email.is_none() {
        kept.email = other.email;
    }
    if kept.plan.is_none() {
        kept.plan = other.plan;
    }
    if brand(&kept.provider, &kept.label).is_some()
        && brand(&other.provider, &other.label).is_none()
    {
        kept.label = other.label;
    }
}

/// `list` (already in the person's order) with one row per account.
#[allow(
    clippy::indexing_slicing,
    reason = "the map stores indices at out.len() and out is only appended, never shortened"
)]
pub(super) fn merge(list: Vec<Connection>) -> Vec<Connection> {
    let mut out: Vec<Connection> = Vec::with_capacity(list.len());
    let mut at: HashMap<(String, String), usize> = HashMap::new();
    for row in list {
        let Some(key) = row.account.clone().map(|account| (row.provider.clone(), account)) else {
            out.push(row);
            continue;
        };
        let Some(&index) = at.get(&key) else {
            at.insert(key, out.len());
            out.push(row);
            continue;
        };
        let kept = &mut out[index];
        if rank(&row) > rank(kept) {
            // The better credential leads the row; it keeps the first one's place.
            let first = std::mem::replace(kept, row);
            let earlier = std::mem::take(&mut kept.merged_ids);
            absorb(kept, first);
            kept.merged_ids.extend(earlier);
        } else {
            absorb(kept, row);
        }
    }
    name(&mut out);
    out
}

/// The provider's own name for an account row, and whether `label` is one cmux generated for it.
fn brand(provider: &str, label: &str) -> Option<&'static str> {
    let (brand, generated): (&'static str, &[&str]) = match provider {
        "openai" => ("ChatGPT", &["ChatGPT"]),
        "anthropic" => ("Claude", &["Claude Code login", "Claude Code", "Claude"]),
        _ => return None,
    };
    let generated = generated.iter().any(|prefix| {
        label.strip_prefix(prefix).is_some_and(|rest| {
            rest.is_empty()
                || (rest.starts_with(" (") && rest.ends_with(')'))
                || rest
                    .strip_prefix(' ')
                    .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
        })
    });
    generated.then_some(brand)
}

fn title(plan: &str) -> String {
    let mut chars = plan.chars();
    chars.next().map(|c| c.to_uppercase().chain(chars).collect()).unwrap_or_default()
}

/// Names account rows for their provider, telling two accounts of one provider apart.
#[allow(
    clippy::indexing_slicing,
    reason = "row indices come from rows.enumerate and plan indices come from plans.enumerate"
)]
fn name(rows: &mut [Connection]) {
    let mut by_provider: HashMap<&'static str, Vec<usize>> = HashMap::new();
    for (index, row) in rows.iter().enumerate() {
        if row.account.is_none() {
            continue;
        }
        if let Some(brand) = brand(&row.provider, &row.label) {
            by_provider.entry(brand).or_default().push(index);
        }
    }
    for (brand, indexes) in by_provider {
        if let [only] = indexes.as_slice() {
            rows[*only].label = brand.to_owned();
            continue;
        }
        let plans: Vec<Option<String>> =
            indexes.iter().map(|&i| rows[i].plan.clone().filter(|p| !p.is_empty())).collect();
        let distinct = plans.iter().all(Option::is_some)
            && plans.iter().enumerate().all(|(i, p)| !plans[..i].contains(p));
        for (n, &index) in indexes.iter().enumerate() {
            rows[index].label = match (&plans[n], distinct) {
                (Some(plan), true) => format!("{brand} {}", title(plan)),
                _ if n == 0 => brand.to_owned(),
                _ => format!("{brand} {}", n + 1),
            };
        }
    }
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    fn row(id: &str, kind: &'static str, provider: &str, account: Option<&str>) -> Connection {
        Connection {
            id: id.into(),
            credential_instance: None,
            key_revision: None,
            kind,
            provider: provider.into(),
            families: vec![if provider == "anthropic" { "claude" } else { "codex" }.into()],
            label: id.into(),
            email: None,
            plan: None,
            signed_in: true,
            sign_in_reason: None,
            enabled: true,
            default_for: vec![],
            serves_cloud: false,
            can_serve_cloud: false,
            can_check_access: false,
            can_replace_key: None,
            endpoint: None,
            expires_at: None,
            endpoint_credentials: None,
            cloud_families: None,
            launch_harness: None,
            account: account.map(str::to_owned),
            merged_ids: vec![],
        }
    }

    fn labelled(mut c: Connection, label: &str) -> Connection {
        c.label = label.into();
        c
    }

    fn ids(rows: &[Connection]) -> Vec<&str> {
        rows.iter().map(|c| c.id.as_str()).collect()
    }

    fn labels(rows: &[Connection]) -> Vec<&str> {
        rows.iter().map(|c| c.label.as_str()).collect()
    }

    const ONE: &str = "acct-test-1:user-test-1";
    const TWO: &str = "acct-test-2:user-test-2";

    #[test]
    fn chatgpt_account_needs_both_workspace_and_user() {
        assert_eq!(chatgpt_account(Some("acct-test-1"), Some("user-test-1")).as_deref(), Some(ONE));
        assert_eq!(chatgpt_account(None, Some("user-test-1")), None);
        assert_eq!(chatgpt_account(Some("acct-test-1"), Some(" ")), None);
    }

    /// Leo's list: the Codex CLI login, Sign in with ChatGPT and an added "ChatGPT 2" login of
    /// one ChatGPT account are one row, which the Cloud-capable sign-in leads.
    #[test]
    fn sources_of_one_chatgpt_account_are_one_row() {
        let mut plan = labelled(row("chatgpt", "chatgpt-plan", "openai", Some(ONE)), "ChatGPT");
        plan.can_serve_cloud = true;
        plan.serves_cloud = true;
        let mut cli = labelled(
            row("codex-login", "codex-login", "openai", Some(ONE)),
            "ChatGPT (Codex CLI login)",
        );
        cli.default_for = vec!["codex".into()];
        let rows = merge(vec![
            cli,
            labelled(
                row("claude-login", "claude-login", "anthropic", Some("acct-test-a")),
                "Claude Code login",
            ),
            plan,
            labelled(row("claude-token", "claude-token", "anthropic", None), "Claude Code token"),
            labelled(row("chatgpt-2", "subscription", "openai", Some(ONE)), "ChatGPT 2"),
            labelled(row("antigravity-login", "native-login", "antigravity", None), "Antigravity"),
        ]);
        assert_eq!(ids(&rows), ["chatgpt", "claude-login", "claude-token", "antigravity-login"]);
        assert_eq!(labels(&rows), ["ChatGPT", "Claude", "Claude Code token", "Antigravity"]);
        assert_eq!(rows[0].merged_ids, ["codex-login", "chatgpt-2"]);
        assert_eq!(rows[0].default_for, ["codex"], "the CLI login's default carries over");
        assert!(rows[0].serves_cloud);
    }

    #[test]
    fn two_chatgpt_accounts_stay_two_rows() {
        let mut first = labelled(
            row("codex-login", "codex-login", "openai", Some(ONE)),
            "ChatGPT (Codex CLI login)",
        );
        first.plan = Some("plus".into());
        let mut second = labelled(row("chatgpt", "chatgpt-plan", "openai", Some(TWO)), "ChatGPT");
        second.plan = Some("pro".into());
        let rows = merge(vec![first, second]);
        assert_eq!(ids(&rows), ["codex-login", "chatgpt"]);
        assert_eq!(labels(&rows), ["ChatGPT Plus", "ChatGPT Pro"]);
        assert!(rows.iter().all(|c| c.merged_ids.is_empty()));

        // One plan for both: numbered in list order.
        let rows = merge(vec![
            labelled(row("a", "chatgpt-plan", "openai", Some(ONE)), "ChatGPT"),
            labelled(row("b", "chatgpt-plan", "openai", Some(TWO)), "ChatGPT"),
        ]);
        assert_eq!(labels(&rows), ["ChatGPT", "ChatGPT 2"]);
    }

    /// A one-workspace Team: two users of one ChatGPT account id are two accounts.
    #[test]
    fn two_users_of_one_workspace_stay_two_rows() {
        let a = chatgpt_account(Some("acct-test-1"), Some("user-test-1"));
        let b = chatgpt_account(Some("acct-test-1"), Some("user-test-2"));
        let rows = merge(vec![
            row("a", "chatgpt-plan", "openai", a.as_deref()),
            row("b", "chatgpt-plan", "openai", b.as_deref()),
        ]);
        assert_eq!(ids(&rows), ["a", "b"]);
    }

    /// The merged row takes the place of its account's first row, in the person's order.
    #[test]
    fn order_is_kept() {
        let mut plan = row("chatgpt", "chatgpt-plan", "openai", Some(ONE));
        plan.can_serve_cloud = true;
        let rows = merge(vec![
            row("openai-key", "api-key", "openai", None),
            row("codex-login", "codex-login", "openai", Some(ONE)),
            row("claude-login", "claude-login", "anthropic", Some("acct-test-a")),
            plan,
            row("chatgpt-3", "chatgpt-plan", "openai", Some(TWO)),
        ]);
        assert_eq!(ids(&rows), ["openai-key", "chatgpt", "claude-login", "chatgpt-3"]);
    }

    /// A signed-out source never leads over a working one, and a turned-off one never does.
    #[test]
    fn the_working_credential_leads() {
        let mut plan = row("chatgpt", "chatgpt-plan", "openai", Some(ONE));
        plan.can_serve_cloud = true;
        plan.signed_in = false;
        let rows = merge(vec![plan, row("codex-login", "codex-login", "openai", Some(ONE))]);
        assert_eq!(ids(&rows), ["codex-login"]);
        assert_eq!(rows[0].merged_ids, ["chatgpt"]);
    }

    #[test]
    fn a_name_the_person_typed_stays() {
        let rows = merge(vec![
            labelled(row("work", "subscription", "openai", Some(ONE)), "Work"),
            labelled(
                row("codex-login", "codex-login", "openai", Some(TWO)),
                "ChatGPT (Codex CLI login)",
            ),
        ]);
        assert_eq!(labels(&rows), ["Work", "ChatGPT"]);
    }

    #[test]
    fn a_name_the_person_typed_survives_a_better_duplicate_credential() {
        let custom = labelled(row("work", "subscription", "openai", Some(ONE)), "Work");
        let mut plan = labelled(row("chatgpt", "chatgpt-plan", "openai", Some(ONE)), "ChatGPT");
        plan.can_serve_cloud = true;

        for sources in [vec![custom.clone(), plan.clone()], vec![plan, custom]] {
            let rows = merge(sources);
            assert_eq!(ids(&rows), ["chatgpt"]);
            assert_eq!(labels(&rows), ["Work"]);
        }
    }

    #[test]
    fn rows_without_an_account_never_merge() {
        let rows = merge(vec![
            row("claude-token", "claude-token", "anthropic", None),
            row("claude-token-2", "claude-token", "anthropic", None),
        ]);
        assert_eq!(ids(&rows), ["claude-token", "claude-token-2"]);
    }
}
