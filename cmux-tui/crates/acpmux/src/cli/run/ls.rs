//! `acpmux ls`'s flags, row filters (`--live`, `--host HOST`) and handler. A busy host lists
//! thousands of sessions, most of them closed, which no agent can read whole: with no filter the
//! text view is the compact one (`cli/ls_table.rs`), which counts what it hides and names the
//! flag that shows it. `--json` with no flag is the full list, unchanged: scripts (lane-place,
//! pr-owner and the reconcilers) read every row. The list is read in pages however large it is
//! (`ls_pages.rs`), and `--cursor` reads one. A listing never starts a daemon
//! (`daemon/running.rs`).

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use acpmux_book::index::Summary;
use acpmux_client::wire::ListView;
use anyhow::Result;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::ls_pages::{self, PAGE_ROWS, Plan, Step};
use crate::cli::list_read::{self, Via};
use crate::cli::select::{self, parse_fields, project_fields, text_field};
use crate::client::Client;
use crate::daemon::connect_running;
use crate::errors;
use crate::ls_table::{self, View};
use crate::rpc::method;

/// `acpmux ls`'s flags (`cli/command.rs` `Command::Ls`).
#[derive(clap::Args, Debug, Clone)]
pub struct LsArgs {
    /// Only sessions whose handle, ID, or name matches (a name glob: `*`, `?`; `host/glob` for one
    /// peer's), or with this session id (bare, or a peer's `host/id`).
    #[arg(value_name = "PATTERN")]
    patterns: Vec<String>,
    /// The same as a PATTERN (repeatable): `--name 'review-*'`.
    #[arg(long = "name", value_name = "PATTERN")]
    name_patterns: Vec<String>,
    /// Include tool inventories in JSON rows (otherwise read `session info SESSION`); a peer's
    /// rows' are read from each session's peer.
    #[arg(long)]
    with_tools: bool,
    /// Only sessions in this state: running, ready, idle, closed, waiting.
    #[arg(long)]
    status: Option<String>,
    /// Only sessions with a pending permission request.
    #[arg(long)]
    pending: bool,
    /// Only sessions carrying this tag (key or key=value).
    #[arg(long)]
    tag: Option<String>,
    /// Only settled chats (archived with a reason, `hub/auto_settle.rs`): the same as
    /// `--tag settled`.
    #[arg(long, conflicts_with = "tag")]
    settled: bool,
    /// Return at most N sessions, newest first. With `--json`, `nextCursor` names where the
    /// next ones start (`--cursor`); null when none is left.
    #[arg(long, value_name = "N", value_parser = clap::value_parser!(u64).range(1..))]
    limit: Option<u64>,
    /// Read one page: the sessions after the `nextCursor` a paged `--json` listing printed
    /// (`--limit` of them, else 1000), and the page's own `nextCursor`. An empty one is the
    /// first page. A page may repeat the row the last one ended on, never skip one: a chat and
    /// its copy on a peer updated in the same millisecond share one cursor on older daemons, and
    /// a page of one past it holds two rows, as one row would hand that cursor back.
    #[arg(long, value_name = "CURSOR")]
    cursor: Option<String>,
    /// Select comma-separated fields from each session record; a dotted path reads a nested
    /// one (`turn.activity`, `lane.state`, `tags.area`).
    #[arg(long, value_name = "FIELD[,FIELD…]")]
    fields: Option<String>,
    /// Only sessions updated within this duration (for example `24h` or `30m`).
    #[arg(long, value_name = "DURATION")]
    since: Option<String>,
    /// Only live sessions: any status but closed.
    #[arg(long)]
    live: bool,
    /// Only closed sessions (`--status closed`); `--json` rows carry `close`: who closed each,
    /// why, and its outcome (`done`, `dropped`, `unfinished`).
    #[arg(long, conflicts_with_all = ["live", "status"])]
    closed: bool,
    /// Only sessions on this machine: its name, or this machine's (`local` too). `--host` still
    /// works. Without it `ls` lists every machine's sessions, and says so on stderr: a script
    /// after its own sessions passes `--machine local`.
    #[arg(long = "machine", alias = "host", value_name = "MACHINE")]
    host: Option<String>,
    /// Text view: also what the compact view hides (closed, reviewer, sub- and unnamed sessions).
    #[arg(long, short)]
    all: bool,
    /// Text view: every column (AGENT, STATUS, STUCK, the usage columns and LAST, the last
    /// prompt); the daemon reads each chat's usage first.
    #[arg(long, short)]
    wide: bool,
    /// Only the leaders: each live session other live sessions report to (their tag
    /// `lane.reportsTo`), once, with `reports` (those sessions' names), most reports first
    /// (`ls_leads.rs`). The coordinator, its deputies and the area owners each are one.
    #[arg(long, conflicts_with_all = [
        "patterns", "name_patterns", "status", "pending", "tag", "settled", "limit", "cursor", "since", "host", "all",
    ])]
    leads: bool,
    /// Only the archived chats (the chat menu's Archive, `acpmux archive`, or the setting
    /// `agents.chats.archiveInactive`), the newest archive first, with when each was archived and
    /// by whom; `--json` rows carry `archivedAt` and `archivedBy` (`ls_archived.rs`).
    #[arg(long, conflicts_with = "leads")]
    archived: bool,
    /// Internal: read the send relay's listing once and keep it as the cache a listing that
    /// misses the far budget serves (`cli/ls_far.rs` starts it detached).
    #[arg(long, hide = true)]
    refresh_relay_cache: bool,
}

/// The v1 list `ls` pages when its daemon has no list surface or rows by key (`list_read.rs`).
const V1_PAGES: &str = method::MUX_SESSIONS;

/// `ls --cursor C`: one v1 page, a v1 read kept. It moves before the v1 list is deleted.
const CURSOR_PAGE: &str = method::MUX_SESSIONS;

/// A one-shot listing must leave a stalled joined route with an actionable error. The per-step
/// bound catches a request that never gets a reply, while the total bound covers paging and the
/// optional relay/SSH recovery reads together.
const LS_STEP_DEADLINE: Duration = Duration::from_secs(4);
pub(crate) const LS_TOTAL_DEADLINE: Duration = Duration::from_secs(15);
// RFD 0050 rule 5: the relay listing inside `ls` ends before `ls` does.
const _: () = assert!(
    crate::send_relay::LS_DEADLINE.as_millis() < LS_TOTAL_DEADLINE.as_millis(),
    "the relay listing's bound must nest inside the ls budget"
);

const LOCAL_ROUTE: &str = "local daemon";

#[derive(Clone)]
struct ListBudget {
    deadline: tokio::time::Instant,
    machine: String,
    route: &'static str,
}

impl ListBudget {
    fn new(machine: Option<&str>) -> Self {
        let machine = machine.filter(|name| !name.trim().is_empty()).unwrap_or("local");
        let remote = !machine.eq_ignore_ascii_case("local")
            && !crate::pairing::machine_name().eq_ignore_ascii_case(machine);
        Self {
            deadline: tokio::time::Instant::now() + LS_TOTAL_DEADLINE,
            machine: machine.to_owned(),
            route: if remote { "hub/carrier" } else { LOCAL_ROUTE },
        }
    }
}

async fn bounded_step<T>(
    budget: &ListBudget,
    step: &str,
    future: impl Future<Output = T>,
) -> Result<T> {
    let remaining = budget
        .deadline
        .saturating_duration_since(tokio::time::Instant::now())
        .min(LS_STEP_DEADLINE);
    if remaining.is_zero() {
        return Err(timeout_error(budget, step, LS_TOTAL_DEADLINE));
    }
    tokio::time::timeout(remaining, future)
        .await
        .map_err(|_| timeout_error(budget, step, remaining))
}

async fn bounded_total<T>(
    budget: &ListBudget,
    step: &str,
    future: impl Future<Output = T>,
) -> Result<T> {
    let remaining = budget.deadline.saturating_duration_since(tokio::time::Instant::now());
    if remaining.is_zero() {
        return Err(timeout_error(budget, step, LS_TOTAL_DEADLINE));
    }
    tokio::time::timeout(remaining, future)
        .await
        .map_err(|_| timeout_error(budget, step, LS_TOTAL_DEADLINE))
}

/// A stalled step: a `timeout` (retryable) naming the machine, the route, the step and the
/// budget, never a daemon that is gone (it answered the connect).
fn timeout_error(budget: &ListBudget, step: &str, waited: Duration) -> anyhow::Error {
    let next = if budget.route == LOCAL_ROUTE {
        format!(
            "the daemon is not answering (`{} daemon status` shows why)",
            crate::program_name::program()
        )
    } else {
        "the machine is not answering (`acpmux machine ls` shows its link)".to_owned()
    };
    errors::AppError::timeout(format!(
        "acpmux ls for machine {:?} via {}: {} step stalled after {:.0?} (ls budget {:.0?}): {next}",
        budget.machine, budget.route, step, waited, LS_TOTAL_DEADLINE
    ))
    .retryable()
    .into()
}

async fn request_bounded(
    client: &Client,
    method: &str,
    params: Value,
    budget: Option<&ListBudget>,
) -> Result<Value> {
    match budget {
        Some(budget) => bounded_step(budget, "request", client.request(method, params)).await?,
        None => client.request(method, params).await,
    }
}

pub(super) async fn run(args: LsArgs, json_out: bool) -> Result<()> {
    // A listing never starts a daemon (hq#4897 failure 4: an empty one on a dead socket read as
    // a host with no sessions).
    if args.refresh_relay_cache {
        return crate::ls_far::refresh_now().await;
    }
    let budget = ListBudget::new(args.host.as_deref());
    let client = bounded_step(&budget, "connect", connect_running()).await??;
    // The far reads (relay, down ssh peers) run beside the local read on a short budget of
    // their own: they never make it fail or wait past that budget (`cli/ls_far.rs`).
    let far =
        wants_far(&args).then(|| crate::ls_far::start(client.clone(), crate::ls_far::budget()));
    let via = Via::daemon();
    let (out, scope) = bounded_total(
        &budget,
        "read",
        scoped_output_with_budget(
            args,
            json_out,
            &client,
            via,
            crate::store::now_ms(),
            Some(&budget),
            far,
        ),
    )
    .await??;
    // The scope line goes to stderr, never stdout: a script reading the JSON reads the same
    // bytes with it or without it.
    if let Some(line) = scope {
        eprintln!("{line}");
    }
    print!("{out}");
    Ok(())
}

/// `acpmux machine cells` (`cell_report.rs`): the live rows `acpmux ls --live --json` lists,
/// within the same bounds, judged against fleet-registry.json.
pub(super) async fn cells(json_out: bool) -> Result<()> {
    #[derive(clap::Parser)]
    struct Ls {
        #[command(flatten)]
        args: LsArgs,
    }
    let args = <Ls as clap::Parser>::try_parse_from(["ls", "--live"])?.args;
    let budget = ListBudget::new(None);
    let client = bounded_step(&budget, "connect", connect_running()).await??;
    let far =
        wants_far(&args).then(|| crate::ls_far::start(client.clone(), crate::ls_far::budget()));
    let now = crate::store::now_ms();
    let (out, _) = bounded_total(
        &budget,
        "read",
        scoped_output_with_budget(args, true, &client, Via::daemon(), now, Some(&budget), far),
    )
    .await??;
    let rows: Value = serde_json::from_str(&out)?;
    let rows = match &rows {
        Value::Array(r) => r.as_slice(),
        other => other.get("sessions").and_then(Value::as_array).map_or(&[][..], Vec::as_slice),
    };
    let (registry, own) = (crate::placement::load_registry(), crate::pairing::machine_name());
    let report = crate::cell_report::report(registry.as_ref(), rows, now, &own);
    if json_out {
        println!("{}", serde_json::to_string_pretty(&report)?);
    } else {
        crate::cell_report::lines(&report).iter().for_each(|l| println!("{l}"));
    }
    Ok(())
}

/// What `acpmux ls` prints for `args`, read from `client`'s daemon `via` the v2 list or v1's
/// pages, with ages as of `now`. The tests read it; `run` takes [`scoped_output`]'s line too.
#[cfg(test)]
pub(crate) async fn output(
    args: LsArgs,
    json_out: bool,
    client: &Arc<Client>,
    via: Via,
    now: u64,
) -> Result<String> {
    Ok(scoped_output(args, json_out, client, via, now).await?.0)
}

/// [`output`] (stdout), and the line `ls` writes to stderr when the rows it lists come from
/// more than this machine ([`scope_line`]).
#[cfg(test)]
pub(crate) async fn scoped_output(
    args: LsArgs,
    json_out: bool,
    client: &Arc<Client>,
    via: Via,
    now: u64,
) -> Result<(String, Option<String>)> {
    scoped_output_with_budget(args, json_out, client, via, now, None, None).await
}

/// [`scoped_output`] with the same total bound as the command path. The bounded path uses the
/// cheap counts status read before opening the v2 list, so compact text output keeps its live-only
/// view instead of falling back to the legacy full-session pages.
#[cfg(test)]
pub(crate) async fn scoped_output_with_test_budget(
    args: LsArgs,
    client: &Arc<Client>,
    via: Via,
    now: u64,
    far: crate::ls_far::FarRead,
) -> Result<(String, Option<String>)> {
    let budget = ListBudget::new(None);
    scoped_output_with_budget(args, false, client, via, now, Some(&budget), Some(far)).await
}

/// [`scoped_output`] with the far reads given (a stub relay in the tests).
#[cfg(test)]
pub(crate) async fn scoped_output_with_far(
    args: LsArgs,
    json_out: bool,
    client: &Arc<Client>,
    via: Via,
    now: u64,
    far: crate::ls_far::FarRead,
) -> Result<(String, Option<String>)> {
    scoped_output_with_budget(args, json_out, client, via, now, None, Some(far)).await
}

/// Whether a listing reads other machines beyond this daemon: not one page (`--cursor`) or
/// this machine alone (`--machine local`).
fn wants_far(args: &LsArgs) -> bool {
    let one_page = args.cursor.as_deref().is_some_and(|c| !c.is_empty());
    let own = crate::pairing::machine_name();
    let local_only =
        RowFilter::new(false, args.host.as_deref(), own).is_ok_and(|rows| rows.local_only());
    !one_page && !local_only
}

async fn scoped_output_with_budget(
    args: LsArgs,
    json_out: bool,
    client: &Arc<Client>,
    via: Via,
    now: u64,
    budget: Option<&ListBudget>,
    far: Option<crate::ls_far::FarRead>,
) -> Result<(String, Option<String>)> {
    let LsArgs {
        mut patterns,
        name_patterns,
        status,
        pending,
        tag,
        settled,
        limit,
        cursor,
        fields,
        since,
        with_tools,
        live,
        host,
        all,
        wide,
        leads,
        archived,
        closed,
        refresh_relay_cache: _,
    } = args;
    let tag = tag.or_else(|| settled.then(|| crate::hub::auto_settle::SETTLED_TAG.to_owned()));
    // `--closed` is `--status closed` (clap refuses the two together).
    let status = if closed { Some("closed".to_owned()) } else { status };
    // The leaders need every live row: the sessions that report are read with them.
    let live = live || leads;
    patterns.extend(name_patterns);
    let named = !patterns.is_empty();
    let machines = named_machines(&patterns, host.as_deref());
    let since_ms = since.as_deref().map(parse_duration_ms).transpose()?;
    let selected = limit.is_some() || fields.is_some() || since_ms.is_some();
    let fields = fields.as_deref().map(parse_fields).transpose()?;
    let rows = RowFilter::new(live, host.as_deref(), crate::pairing::machine_name())?;
    // Any filter at all: the text view hides none of the rows it keeps (`ls_table.rs`).
    let filtered = rows.narrows()
        || status.is_some()
        || pending
        || tag.is_some()
        || selected
        || named
        || cursor.is_some()
        || archived;
    // The compact view: closed rows are hidden and counted, so only the live view is read and
    // the count comes from `_acpmux/status`.
    let compact = !json_out && fields.is_none() && !filtered && !all;
    // The text view says which peers are down; read alongside the list. A bounded compact listing
    // only needs the cheap counts form, which supplies `closedListed` before opening the v2 list.
    let mut peers = (!json_out && fields.is_none() && (budget.is_none() || compact)).then(|| {
        let client = client.clone();
        let budget = budget.cloned();
        tokio::spawn(async move {
            match budget {
                Some(budget) => {
                    let mut counts = json!({});
                    counts.set(crate::rpc::LIST_COUNTS, json!(true));
                    request_bounded(&client, method::MUX_STATUS, counts, Some(&budget)).await
                }
                None => client.request(method::MUX_STATUS, json!({})).await,
            }
        })
    });
    // The daemon drops what it can before it pages (`hub/session_pages.rs`): closed rows for
    // `--live`, other statuses for `--status`, peers' rows for `--host` this machine. One too
    // old for a filter sends the rows anyway, and `keeps` drops them below. A peer's name is
    // matched here only: `--host` takes it in any case, the daemon's `peer` in one.
    let mut params = json!({});
    if with_tools {
        params.set("withTools", json!(true));
    }
    // Only a listing that shows usage has the daemon read it first (`hub/usage_view.rs`); the
    // compact one shows the rows as they are. Every page asks; the daemon reads at most once
    // in 5 s, so the pages after the first take the rows that read left.
    let usage = shows_usage(wide, json_out, fields.as_deref());
    if usage {
        params.set("usage", json!(true));
    }
    if live {
        params.set("excludeStatus", json!(["closed"]));
    }
    let daemon_status = status.as_deref().filter(|s| !matches!(*s, "stuck" | "waiting"));
    if let Some(status) = daemon_status {
        params.set("status", json!(status));
    }
    if rows.local_only() {
        params.set("localOnly", json!(true));
    }
    // `--fields` with no filter of this side's that reads other members: the daemon sends only
    // those members of each row (`hub/page_first.rs` `row_fields`), not whole rows to be cut
    // here. A daemon from before it sends whole rows, cut below as before.
    let reads_more = named
        || tag.is_some()
        || pending
        || leads
        || with_tools
        || matches!(status.as_deref(), Some("stuck" | "waiting"));
    if let Some(fields) = fields.as_deref()
        && !reads_more
    {
        params.set("fields", json!(fields));
    }
    let cutoff = since_ms.map(|duration| crate::store::now_ms().saturating_sub(duration));
    let keeps = |s: &Value| {
        let pend = s.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0;
        let st = s.get("status").and_then(Value::as_str).unwrap_or("");
        let status_ok = match status.as_deref() {
            None => true,
            Some("stuck") => s["state"] == "stuck",
            Some("waiting") => pend,
            Some(want) => st == want,
        };
        let tag_ok = tag.as_deref().is_none_or(|t| select::tag_matches(s, t));
        let name_ok = !named || select::name_matches(s, &patterns);
        let archive_ok = !archived || super::ls_archived::archived(s);
        status_ok && (!pending || pend) && tag_ok && name_ok && archive_ok && rows.keeps(s)
    };
    let step = |s: &Value| {
        // Newest first: a row older than `--since` ends the read.
        if cutoff.is_some_and(|at| s.get("updatedAt").and_then(Value::as_u64).unwrap_or(0) < at) {
            Step::Stop
        } else if keeps(s) {
            Step::Keep
        } else {
            Step::Skip
        }
    };
    // `--cursor` reads one page (of `--limit` rows); `--limit` alone, the newest rows up to it;
    // neither, every page.
    let paged = cursor.is_some() || limit.is_some();
    let want = if cursor.is_some() {
        None
    } else {
        limit.map(|n| usize::try_from(n).unwrap_or(usize::MAX))
    };
    let plan = Plan {
        size: cursor.is_some().then_some(limit).flatten().unwrap_or(PAGE_ROWS),
        want,
        one: cursor.is_some(),
        // A filter only this side applies thins the pages: asking for just the rows still
        // wanted could then take a request per row.
        exact: !named
            && !archived
            && tag.is_none()
            && !pending
            && (status.is_none() || daemon_status.is_some())
            && (host.is_none() || rows.local_only()),
    };
    let cursor = cursor.filter(|c| !c.is_empty());
    let one_page = cursor.is_some();
    let live_status = status.as_deref().is_some_and(|s| s != "closed");
    // The v1 list a `--limit` read's `nextCursor` speaks of holds closed rows unless a daemon
    // filter drops them: such a read walks the whole view to know.
    let daemon_live = live || daemon_status.is_some_and(|s| s != "closed");
    let view = if daemon_live || (want.is_none() && (pending || live_status || compact)) {
        ListView::Live
    } else {
        ListView::All
    };
    let walks_all = view == ListView::All;
    let mut status_read = None;
    if (compact || walks_all)
        && let Some(read) = peers.take()
    {
        status_read = Some(read.await.ok().and_then(Result::ok));
    }
    // Only the counts and peers (`listCounts`): the full status waits on its host, disk and
    // agent reads, and this read runs before the list (#58414). A `--machine local` listing reads
    // neither peers nor remote closed rows, so it skips this probe and stays on the v2 index.
    let local_only = rows.local_only();
    if walks_all && !local_only && status_read.is_none() {
        let mut counts = json!({});
        counts.set(crate::rpc::LIST_COUNTS, json!(true));
        status_read = Some(request_bounded(client, method::MUX_STATUS, counts, budget).await.ok());
    }
    let closed_listed = status_read
        .as_ref()
        .and_then(|status| status.as_ref()?.get("closedListed")?.as_u64())
        .map(|n| usize::try_from(n).unwrap_or(usize::MAX));
    // `--cursor` is a v1 read kept; it moves before the v1 list is deleted. The compact view
    // needs the closed count: a status without it means the v1 path. A walk of the whole view
    // reads v1 while another machine's closed row is listed (decision 213), except `--machine
    // local`, which never lists another machine's rows.
    let known_peers =
        status_read.as_ref().and_then(|status| status.as_ref()?.get("peers")?.as_array().cloned());
    let remote_closed = walks_all
        && !local_only
        && list_read::closed_remote_listed(status_read.as_ref().and_then(Option::as_ref));
    let source = if !one_page && !remote_closed && (!compact || closed_listed.is_some()) {
        match budget {
            Some(budget) => {
                bounded_step(
                    budget,
                    "request",
                    via.open_scoped(client, known_peers.as_deref(), local_only),
                )
                .await??
            }
            None => via.open_scoped(client, known_peers.as_deref(), local_only).await?,
        }
    } else {
        None
    };
    let (read, closed) = match source {
        Some(mut source) => {
            let may_keep = |s: &Summary| {
                let peer = (s.origin != "local").then_some(s.origin.as_str());
                (!live || !list_read::closed(s))
                    && (status.as_deref() != Some("closed") || list_read::closed(s))
                    && (!live_status || !list_read::closed(s))
                    && (!(pending || status.as_deref() == Some("waiting")) || list_read::pending(s))
                    && rows.keeps(&json!({"peer": peer}))
                    && (!named
                        || list_read::name_probe(s)
                            .is_none_or(|probe| select::name_matches(&probe, &patterns)))
            };
            let lists = |s: &Summary| {
                if (live && list_read::closed(s)) || (rows.local_only() && s.origin != "local") {
                    return Some(false);
                }
                match daemon_status {
                    None => Some(true),
                    Some("closed") => Some(list_read::closed(s)),
                    Some(_) if list_read::closed(s) => Some(false),
                    Some(_) => None,
                }
            };
            let lists_row = |r: &Value| {
                (!live || is_live(r))
                    && daemon_status.is_none_or(|st| r["status"].as_str() == Some(st))
                    && (!rows.local_only() || r["peer"].as_str().is_none())
            };
            let form = list_read::Form {
                view,
                may_keep: &may_keep,
                keeps: &keeps,
                cutoff,
                want: want.map(|n| list_read::Want {
                    rows: n,
                    lists: &lists,
                    lists_row: &lists_row,
                }),
                with_tools,
                usage,
            };
            let fetched = match budget {
                Some(budget) => {
                    crate::cli::slow_notice::noted(
                        "the session list",
                        bounded_step(budget, "read", source.read(form)),
                    )
                    .await??
                }
                None => {
                    crate::cli::slow_notice::noted("the session list", source.read(form)).await?
                }
            };
            let closed = if compact { closed_listed.unwrap_or(0) } else { 0 };
            (ls_pages::Pages { rows: fetched.rows, next: fetched.next }, closed)
        }
        None => {
            let list = if one_page { CURSOR_PAGE } else { V1_PAGES };
            let fetch = |page: Value| {
                let client = client.clone();
                let budget = budget.cloned();
                async move { request_bounded(&client, list, page, budget.as_ref()).await }
            };
            let read = match budget {
                Some(budget) => {
                    crate::cli::slow_notice::noted(
                        "the session list",
                        bounded_step(
                            budget,
                            "read",
                            ls_pages::read(params, cursor, plan, step, fetch),
                        ),
                    )
                    .await??
                }
                None => {
                    crate::cli::slow_notice::noted(
                        "the session list",
                        ls_pages::read(params, cursor, plan, step, fetch),
                    )
                    .await?
                }
            };
            (read, 0)
        }
    };
    let mut sessions = read.rows;
    // A peer's row comes without its tools (`ls_tools.rs`): each is read from the peer, for
    // the views that print them.
    if with_tools && (json_out || fields.is_some()) {
        let unread = super::ls_tools::fill(&mut sessions, |key| {
            let client = client.clone();
            let budget = budget.cloned();
            async move {
                let params = json!({"sessionId": key, "waitLogs": false});
                request_bounded(&client, method::MUX_INFO, params, budget.as_ref()).await
            }
        })
        .await;
        if unread > 0 {
            eprintln!(
                "acpmux: the tools of {unread} peer session(s) could not be read; they are listed without them"
            );
        }
    }
    // A host with no peer that reaches the other machines (an agent VM) lists theirs through its
    // send relay's `lsArgv` (`send_relay.rs`), so `HOST/NAME` is found before it is sent to. Not
    // for one page (`--cursor`) or this machine alone.
    let mut merged = 0;
    let mut remote = None;
    let mut far_line = None;
    if !one_page && !rows.local_only() {
        let far = far
            .unwrap_or_else(|| crate::ls_far::start(client.clone(), crate::ls_far::budget()))
            .only_machines(machines);
        let far = far.finish().await;
        let wanted = |s: &Value| {
            keeps(s)
                && cutoff
                    .is_none_or(|at| s.get("updatedAt").and_then(Value::as_u64).unwrap_or(0) >= at)
        };
        if let Some(relay) = far.relay {
            let now = crate::store::now_ms();
            remote = Some(relay.json(now));
            far_line = relay.line(now);
            let rows: Vec<Value> = relay.rows.into_iter().filter(|s| wanted(s)).collect();
            merged = crate::send_relay::merge_rows(&mut sessions, rows);
        }
        // A down `ssh://` peer's rows are the ones its link left: read again over ssh and put
        // in their place (`cli/ls_ssh.rs`).
        if !far.ssh_hosts.is_empty() {
            let rows: Vec<Value> = far.ssh_rows.into_iter().filter(|s| wanted(s)).collect();
            merged += crate::ls_ssh::replace_rows(&mut sessions, &far.ssh_hosts, rows).max(1);
        }
    }
    if leads {
        sessions = super::ls_leads::leaders(&sessions);
    }
    if archived {
        sessions = super::ls_archived::rows(sessions);
    }
    if (selected || merged > 0) && !leads && !archived {
        sessions.sort_by(|a, b| {
            b.get("updatedAt")
                .and_then(Value::as_u64)
                .unwrap_or(0)
                .cmp(&a.get("updatedAt").and_then(Value::as_u64).unwrap_or(0))
                .then_with(|| {
                    a.get("sessionId")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .cmp(b.get("sessionId").and_then(Value::as_str).unwrap_or(""))
                })
        });
    }
    if merged > 0
        && let Some(limit) = limit
    {
        sessions.truncate(usize::try_from(limit).unwrap_or(usize::MAX));
    }
    // Only JSON and field projections can display links. Keep the text
    // table cheap even when listing thousands of archived chats.
    if json_out || fields.is_some() {
        for session in &mut sessions {
            add_session_links(session);
        }
    }
    // Read before `--fields` drops `peer`. A far read that missed its budget says so first.
    let scope = match (far_line, scope_line(&sessions)) {
        (Some(far), Some(scope)) => Some(format!("{far}\n{scope}")),
        (far, scope) => far.or(scope),
    };
    if let Some(fields) = fields.as_deref() {
        sessions = sessions.into_iter().map(|s| project_fields(&s, fields)).collect();
    }
    let mut v = json!({"sessions": sessions});
    // A paged read hands on where the next rows start (null: none is left; absent: the whole
    // list of a daemon too old for pages, which takes no cursor).
    if let Some(next) = read.next.filter(|_| paged) {
        v.set("nextCursor", next);
    }
    // Whether the relay's rows are fresh, served from its cache (`stale` rows), or missing.
    if let Some(remote) = remote {
        v.set("remote", remote);
    }
    let mut out = String::new();
    if json_out {
        out.push_str(&serde_json::to_string_pretty(&v).unwrap_or_default());
        out.push('\n');
        return Ok((out, scope));
    }
    let sessions = match v.get_mut("sessions") {
        Some(Value::Array(rows)) => std::mem::take(rows),
        _ => Vec::new(),
    };
    if let Some(fields) = fields.as_deref() {
        out.push_str(&fields.join("\t"));
        out.push('\n');
        for session in sessions {
            let cells: Vec<String> =
                fields.iter().map(|field| text_field(select::field(&session, field))).collect();
            out.push_str(&cells.join("\t"));
            out.push('\n');
        }
        return Ok((out, scope));
    }
    if leads {
        out.push_str(&super::ls_leads::render(&sessions));
        return Ok((out, scope));
    }
    if archived {
        out.push_str(&super::ls_archived::render(&sessions, now));
        return Ok((out, scope));
    }
    let status = match (status_read, peers) {
        (Some(read), _) => read,
        (None, Some(read)) => read.await.ok().and_then(Result::ok),
        (None, None) => None,
    };
    let peers = status.as_ref().and_then(|s| s.get("peers")).and_then(Value::as_array).cloned();
    let view = View { all, wide };
    let pauses = ls_table::registry_pauses();
    out.push_str(&ls_table::render_counted(
        &sessions,
        closed,
        peers.as_deref(),
        view,
        filtered,
        now,
        &pauses,
    ));
    for line in status.as_ref().map(crate::shadow_admission::ls_lines).unwrap_or_default() {
        out.push_str(&line);
        out.push('\n');
    }
    if let Some(line) = status.as_ref().and_then(outbox_line) {
        out.push_str(&line);
        out.push('\n');
    }
    if let Some(line) = status
        .as_ref()
        .and_then(|s| s.get("outboxStats"))
        .and_then(crate::hub::outbox_stats::ls_line)
    {
        out.push_str(&line);
        out.push('\n');
    }
    Ok((out, scope))
}

/// Enrich a list row with links when the daemon has retained the agent and tab identity.
fn add_session_links(row: &mut Value) {
    if !row["agent_link"].is_string()
        && let Some(link) = crate::workspace_roster::summary_agent_link(row)
    {
        row.set("agent_link", Value::String(link));
    }
    let Some(obj) = row.as_object_mut() else { return };
    if !obj.contains_key("tab_link") {
        let tab_id =
            obj.get("tabId").or_else(|| obj.get("tab_id")).and_then(Value::as_str).or_else(|| {
                ["sessionEnv", "session_env", "env"].iter().find_map(|key| {
                    obj.get(*key)
                        .and_then(Value::as_object)
                        .and_then(|env| env.get("CMUX_TAB_ID").and_then(Value::as_str))
                })
            });
        if let Some(tab_id) = tab_id.and_then(crate::workspace_roster::tab_link) {
            obj.insert("tab_link".into(), Value::String(tab_id));
        }
    }
}

/// The stderr line `acpmux ls` adds when `rows` come from more than this machine. A listing
/// is every machine's sessions, and a script that reads it as its own sends to the fleet (a
/// boot hook's recovery prompt reached other lanes' sessions, 2026-11-20). None when every row
/// is this machine's (no `peer`). The machines count this one when it lists a row.
pub(crate) fn scope_line(rows: &[Value]) -> Option<String> {
    let mut machines = std::collections::BTreeSet::new();
    let mut local = false;
    for row in rows {
        match row.get("peer").and_then(Value::as_str).filter(|p| !p.is_empty()) {
            Some(peer) => {
                machines.insert(peer.to_ascii_lowercase());
            }
            None => local = true,
        }
    }
    if machines.is_empty() {
        return None;
    }
    let n = rows.len();
    let m = machines.len() + usize::from(local);
    let sessions = if n == 1 { "session" } else { "sessions" };
    let on = if m == 1 { "machine" } else { "machines" };
    let here = if local { "" } else { ", none of them this one" };
    Some(format!("ls: {n} {sessions} on {m} {on}{here}; --machine local lists only this one"))
}

/// The line `acpmux ls` ends with while messages wait in this daemon's outbox (`hub/outbox.rs`).
fn outbox_line(status: &Value) -> Option<String> {
    let n = status.get("outboxPending").and_then(Value::as_u64).filter(|n| *n > 0)?;
    let s = if n == 1 { "" } else { "s" };
    Some(format!(
        "{n} message{s} queued here, not delivered yet ({} send --status)",
        crate::program_name::program()
    ))
}

#[cfg(all(test, acpmux_tests_cli))]
mod workspace_roster_tests {
    use super::*;

    #[test]
    fn list_row_gains_agent_and_tab_links_when_ids_are_present() {
        let mut row = json!({
            "family": "claude", "harness": "agent-a",
            "agentSessionId": "01a26287-0000-4000-8000-000000000001",
            "tabId": "tab_0123456789abcdef0123456789abcdef"
        });
        add_session_links(&mut row);
        assert_eq!(row["agent_link"], "cmux://agent/claude/01a26287-0000-4000-8000-000000000001");
        assert_eq!(row["tab_link"], "cmux://tab/tab_0123456789abcdef0123456789abcdef");
    }

    #[test]
    fn list_row_leaves_links_absent_when_metadata_is_missing() {
        let mut row = json!({"harness": "claude", "agentSessionId": null});
        add_session_links(&mut row);
        assert!(row.get("agent_link").is_none());
        assert!(row.get("tab_link").is_none());
    }
}

#[cfg(all(test, acpmux_tests_cli))]
mod outbox_line_tests {
    use super::*;

    #[test]
    fn ls_ends_with_the_messages_still_queued() {
        assert_eq!(outbox_line(&json!({"outboxPending": 0})), None);
        assert_eq!(outbox_line(&json!({})), None);
        assert_eq!(
            outbox_line(&json!({"outboxPending": 2})).as_deref(),
            Some("2 messages queued here, not delivered yet (acpmux send --status)")
        );
    }
}

#[cfg(all(test, acpmux_tests_cli))]
mod timeout_tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn a_stalled_step_names_machine_route_and_step() {
        let budget = ListBudget {
            deadline: tokio::time::Instant::now() + LS_STEP_DEADLINE,
            machine: "joined-vm".to_owned(),
            route: "hub/carrier",
        };
        let pending = tokio::spawn(async move {
            bounded_step(&budget, "handshake", std::future::pending::<()>()).await
        });
        tokio::task::yield_now().await;
        tokio::time::advance(LS_STEP_DEADLINE).await;
        let error = pending.await.unwrap().unwrap_err().to_string();
        assert!(error.contains("joined-vm"));
        assert!(error.contains("hub/carrier"));
        assert!(error.contains("handshake step stalled"));
    }

    #[tokio::test(start_paused = true)]
    async fn a_stalled_listing_names_the_total_read_bound() {
        let budget = ListBudget {
            deadline: tokio::time::Instant::now() + LS_TOTAL_DEADLINE,
            machine: "joined-vm".to_owned(),
            route: "hub/carrier",
        };
        let pending = tokio::spawn(async move {
            bounded_total(&budget, "read", std::future::pending::<()>()).await
        });
        tokio::task::yield_now().await;
        tokio::time::advance(LS_TOTAL_DEADLINE).await;
        let error = pending.await.unwrap().unwrap_err().to_string();
        assert!(error.contains("joined-vm"));
        assert!(error.contains("hub/carrier"));
        assert!(error.contains("read step stalled after 15s"));
    }

    /// A send relay listing that never answers ends at the far budget, well before the total,
    /// so `ls` prints this machine's rows (#50974's case: gcp-codex-swarm-02/03, 2026-11-22).
    #[cfg(unix)]
    #[tokio::test]
    async fn a_relay_listing_that_never_answers_gives_up_before_the_total() {
        let budget = ListBudget {
            deadline: tokio::time::Instant::now() + crate::ls_far::FAR_BUDGET * 2,
            machine: "local".to_owned(),
            route: "local daemon",
        };
        let dir = tempfile::tempdir().unwrap();
        let far = crate::ls_far::start_with(
            Some(crate::ls_far::tests::stalled_relay()),
            dir.path().join(crate::ls_far::CACHE_FILE),
            None,
            crate::ls_far::FAR_BUDGET,
        );
        let read = bounded_total(&budget, "read", far.finish()).await;
        let relay = read.expect("the relay listing outlived the listing's total").relay.unwrap();
        assert!(relay.rows.is_empty() && relay.missed.is_some(), "a warning, not rows");
    }

    /// A stalled local read is a `timeout` to retry, naming the step and the budget, never
    /// `daemon_unreachable` (the daemon answered the connect).
    #[tokio::test(start_paused = true)]
    async fn a_stalled_local_read_is_a_retryable_timeout() {
        let budget = ListBudget::new(None);
        let pending = tokio::spawn(async move {
            bounded_total(&budget, "read", std::future::pending::<()>()).await
        });
        tokio::task::yield_now().await;
        tokio::time::advance(LS_TOTAL_DEADLINE).await;
        let error = pending.await.unwrap().unwrap_err();
        let app = errors::classify(&error);
        assert_eq!(app.detail, "timeout", "{app:?}");
        assert!(app.retryable);
        assert!(app.message.contains("\"local\" via local daemon: read step stalled after 15s"));
        assert!(app.message.contains("ls budget 15s"), "{}", app.message);
        assert!(app.message.contains("daemon status"), "{}", app.message);
        // The same words from anywhere else are a timeout too.
        let plain = anyhow::anyhow!("acpmux ls via local daemon: read step stalled after 4s");
        assert_eq!(errors::classify(&plain).detail, "timeout");
    }
}

pub(crate) fn parse_duration_ms(text: &str) -> Result<u64> {
    let mut rest = text.trim();
    let mut total = 0u64;
    if rest.is_empty() {
        return Err(
            errors::AppError::usage("--since requires a duration such as 30m or 24h").into()
        );
    }
    while !rest.is_empty() {
        let digits = rest.len() - rest.trim_start_matches(|c: char| c.is_ascii_digit()).len();
        if digits == 0 {
            return Err(errors::AppError::usage(format!(
                "invalid --since duration {text:?}; use values such as 30m or 24h"
            ))
            .into());
        }
        let (number_text, after_number) = rest.split_at_checked(digits).unwrap_or((rest, ""));
        let number: u64 = number_text.parse().map_err(|_| {
            errors::AppError::usage(format!(
                "invalid --since duration {text:?}; use values such as 30m or 24h"
            ))
        })?;
        rest = after_number;
        let unit_len = rest.chars().next().map_or(0, char::len_utf8);
        let unit = rest.get(..unit_len).unwrap_or("");
        let multiplier = match unit {
            "s" => 1_000,
            "m" => 60_000,
            "h" => 3_600_000,
            "d" => 86_400_000,
            "w" => 604_800_000,
            _ => {
                return Err(errors::AppError::usage(format!(
                    "invalid --since duration {text:?}; use values such as 30m or 24h"
                ))
                .into());
            }
        };
        total = total
            .checked_add(number.checked_mul(multiplier).ok_or_else(|| {
                errors::AppError::usage(format!("--since duration {text:?} is too large"))
            })?)
            .ok_or_else(|| {
                errors::AppError::usage(format!("--since duration {text:?} is too large"))
            })?;
        rest = rest.get(unit_len..).unwrap_or("");
    }
    Ok(total)
}

/// A projected listing reads usage only if that projection includes it.
fn shows_usage(wide: bool, json_out: bool, fields: Option<&[String]>) -> bool {
    match fields {
        Some(fields) => fields.iter().any(|f| f == "usageStats" || f.starts_with("usageStats.")),
        None => wide || json_out,
    }
}

/// The rows `--live` and `--host` keep.
pub(super) struct RowFilter {
    live: bool,
    host: Option<String>,
    /// This machine's name, which `--host` takes for a local row (as `local` too).
    own: String,
}

impl RowFilter {
    pub(super) fn new(live: bool, host: Option<&str>, own: String) -> Result<Self> {
        let host = host.map(str::trim).filter(|h| !h.is_empty()).map(str::to_ascii_lowercase);
        Ok(Self { live, host, own })
    }

    /// Whether either is set.
    pub(super) fn narrows(&self) -> bool {
        self.live || self.host.is_some()
    }

    /// `--host` names this machine: no peer's row is kept.
    pub(super) fn local_only(&self) -> bool {
        self.host.as_deref().is_some_and(|h| h == "local" || self.own.eq_ignore_ascii_case(h))
    }

    pub(super) fn keeps(&self, row: &Value) -> bool {
        (!self.live || is_live(row))
            && self.host.as_deref().is_none_or(|want| {
                let host = row["peer"].as_str().filter(|p| !p.is_empty());
                match host {
                    Some(peer) => peer.eq_ignore_ascii_case(want),
                    None => want == "local" || self.own.eq_ignore_ascii_case(want),
                }
            })
    }
}

/// The machines a listing can keep rows of (lowercase), when it names them: `--machine HOST`,
/// or patterns that are each `HOST/...` with no glob in HOST (a slash pattern matches only a
/// peer's row, `select::name_matches`). `None`: any machine's row may be kept.
pub(super) fn named_machines(
    patterns: &[String],
    host: Option<&str>,
) -> Option<std::collections::BTreeSet<String>> {
    let host = host.map(str::trim).filter(|h| !h.is_empty()).map(str::to_ascii_lowercase);
    let from_patterns: Option<std::collections::BTreeSet<String>> = if patterns.is_empty() {
        None
    } else {
        patterns
            .iter()
            .map(|pattern| {
                let (machine, _) = pattern.split_once('/')?;
                (!machine.is_empty() && !machine.contains(['*', '?']))
                    .then(|| machine.to_ascii_lowercase())
            })
            .collect()
    };
    match (host, from_patterns) {
        (Some(host), Some(mut machines)) => {
            machines.retain(|m| *m == host);
            Some(machines)
        }
        (Some(host), None) => Some(std::collections::BTreeSet::from([host])),
        (None, machines) => machines,
    }
}

/// Whether a row is a live session: any status but closed.
pub(super) fn is_live(row: &Value) -> bool {
    row["status"].as_str() != Some("closed")
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "ls_tests.rs"]
mod tests;
