//! Squash co-authors for `_acpmux/github/write`: a port of leo-workspace `tools/bot_coauthors.py`
//! `gh-args`. A squash merge a bot lands (`gh pr merge --squash`, or `gh api -X PUT
//! repos/O/R/pulls/N/merge` with `merge_method=squash`) that brings no message of its own gets the
//! message GitHub would write, plus a `Co-authored-by:` trailer for each enrolled person the PR does
//! not credit yet. Enrolled people come from `ACPMUX_BOT_COAUTHORS_FILE` (`{"enabled": bool,
//! "people": [{name, login, email, also}]}`), else `DEFAULT`; `BOT_COAUTHORS=off` or
//! `"enabled": false` turns it off. One GraphQL read through `gh`, under the caller's env as `run()`
//! builds it, bounded to 15 s. Fail open: any error leaves the argv as it came; nothing is refused.

use super::github_write::Call;
use regex::Regex;
use serde_json::Value;
use std::collections::HashSet;
use std::sync::LazyLock;
use std::time::Duration;

const READ_TIMEOUT: Duration = Duration::from_secs(15);

const QUERY: &str = "query($owner:String!,$name:String!,$n:Int!){repository(owner:$owner,name:$name){squashMergeCommitMessage pullRequest(number:$n){number headRefOid body author{login} commits(first:250){totalCount nodes{commit{messageHeadline messageBody authors(first:20){nodes{name email user{login}}}}}}}}}";

static TRAILER: LazyLock<Option<Regex>> = LazyLock::new(|| {
    Regex::new(r"(?im)^co-authored-by:\s*(?P<name>.*?)\s*<(?P<email>[^>]+)>\s*$").ok()
});
static TRAILER_LINE: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z][A-Za-z-]*:\s").ok());
static PR_URL: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"github\.com/([^/]+/[^/]+)/pull/(\d+)").ok());
static API_MERGE: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"^/?repos/([^/]+/[^/]+)/pulls/(\d+)/merge$").ok());

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Person {
    pub name: String,
    pub login: Option<String>,
    pub email: String,
    pub also: Vec<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Author {
    pub name: String,
    pub email: String,
    pub login: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Commit {
    pub headline: String,
    pub body: String,
    pub authors: Vec<Author>,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Pr {
    pub setting: String,
    pub head: String,
    pub body: String,
    pub author: String,
    pub commits: Vec<Commit>,
}

/// Which merge call it is, and where the message goes.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Kind {
    PrMerge,
    Api,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Plan {
    pub kind: Kind,
    pub repo: String,
    pub number: u64,
    pub pin: Option<String>,
}

pub(super) fn default_people() -> Vec<Person> {
    vec![Person {
        name: "Leo Li".into(),
        login: Some("teamleaderleo".into()),
        email: "13091533+teamleaderleo@users.noreply.github.com".into(),
        also: vec!["cheerleaderleo@outlook.com".into()],
    }]
}

/// The enrolled people from the config text: `None` (no file, unreadable) or text that does not
/// parse is `DEFAULT`; `"enabled": false` is nobody.
pub(super) fn load(text: Option<&str>) -> Vec<Person> {
    let Some(doc) = text.and_then(|t| serde_json::from_str::<Value>(t).ok()) else {
        return default_people();
    };
    if doc.get("enabled").and_then(Value::as_bool) == Some(false) {
        return Vec::new();
    }
    let rows = doc.get("people").or(Some(&doc)).and_then(Value::as_array);
    let Some(rows) = rows else { return default_people() };
    let s = |v: &Value, k: &str| {
        v.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned)
    };
    rows.iter()
        .filter_map(|r| {
            Some(Person {
                name: s(r, "name")?,
                email: s(r, "email")?,
                login: s(r, "login"),
                also: r
                    .get("also")
                    .and_then(Value::as_array)
                    .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                    .unwrap_or_default(),
            })
        })
        .collect()
}

fn emails(p: &Person) -> HashSet<String> {
    std::iter::once(&p.email).chain(&p.also).map(|e| e.to_lowercase()).collect()
}

fn trailer(p: &Person) -> String {
    format!("Co-authored-by: {} <{}>", p.name, p.email)
}

fn named_emails(text: &str) -> HashSet<String> {
    TRAILER.iter().flat_map(|r| r.captures_iter(text)).map(|c| c["email"].to_lowercase()).collect()
}

/// `message` with a trailer for each person it does not name yet; unchanged when it names them all.
pub(super) fn append_trailers(message: &str, people: &[Person]) -> String {
    let mut named = named_emails(message);
    let mut lines = Vec::new();
    for p in people {
        let e = emails(p);
        if e.is_disjoint(&named) {
            lines.push(trailer(p));
            named.extend(e);
        }
    }
    if lines.is_empty() {
        return message.to_owned();
    }
    let body = message.trim_end_matches('\n');
    let last = body.rsplit("\n\n").next().unwrap_or("");
    let in_trailers = !body.is_empty()
        && last.lines().all(|l| TRAILER_LINE.as_ref().is_some_and(|r| r.is_match(l)));
    let sep = if in_trailers {
        "\n"
    } else if body.is_empty() {
        ""
    } else {
        "\n\n"
    };
    format!("{body}{sep}{}\n", lines.join("\n"))
}

pub(super) fn credited(person: &Person, pr_author: &str, commits: &[Commit]) -> bool {
    if person.login.as_deref() == Some(pr_author) {
        return true;
    }
    let e = emails(person);
    commits.iter().any(|c| {
        c.authors.iter().any(|a| {
            (person.login.is_some() && a.login == person.login)
                || e.contains(&a.email.to_lowercase())
        }) || !named_emails(&c.body).is_disjoint(&e)
    })
}

/// The message GitHub would write for this squash, with the commit authors and `missing` credited.
pub(super) fn squash_body(pr: &Pr, missing: &[Person]) -> String {
    let commits = &pr.commits;
    let mut body = match pr.setting.as_str() {
        "PR_BODY" => pr.body.trim().to_owned(),
        "BLANK" => String::new(),
        _ if commits.len() == 1 => commits[0].body.trim().to_owned(),
        _ => commits
            .iter()
            .map(|c| {
                let b = c.body.trim();
                if b.is_empty() {
                    format!("* {}", c.headline)
                } else {
                    format!("* {}\n\n{b}", c.headline)
                }
            })
            .collect::<Vec<_>>()
            .join("\n\n"),
    };
    let mut seen = HashSet::new();
    let mut others = Vec::new();
    for a in commits.iter().flat_map(|c| &c.authors) {
        if a.email.is_empty() || a.login.as_deref() == Some(pr.author.as_str()) {
            continue;
        }
        if seen.insert(a.email.to_lowercase()) {
            let name = if a.name.is_empty() { a.email.clone() } else { a.name.clone() };
            others.push(Person { name, login: None, email: a.email.clone(), also: vec![] });
        }
    }
    for c in commits {
        for m in TRAILER.iter().flat_map(|r| r.captures_iter(&c.body)) {
            if seen.insert(m["email"].to_lowercase()) {
                others.push(Person {
                    name: m["name"].to_owned(),
                    login: None,
                    email: m["email"].to_owned(),
                    also: vec![],
                });
            }
        }
    }
    if commits.len() > 1 && !matches!(pr.setting.as_str(), "PR_BODY" | "BLANK") && !body.is_empty()
    {
        body.push_str("\n\n---------");
    }
    others.extend(missing.iter().cloned());
    append_trailers(&body, &others).trim_matches('\n').to_owned()
}

/// The squash message to send, or `None` when there is nothing to add or the read is not trusted.
pub(super) fn message_for(people: &[Person], pr: Option<&Pr>, pin: Option<&str>) -> Option<String> {
    let pr = pr?;
    if people.is_empty() {
        return None;
    }
    if pin.is_some_and(|p| !p.eq_ignore_ascii_case(&pr.head)) {
        return None;
    }
    let missing: Vec<Person> =
        people.iter().filter(|p| !credited(p, &pr.author, &pr.commits)).cloned().collect();
    if missing.is_empty() {
        return None;
    }
    Some(squash_body(pr, &missing))
}

fn pr_merge_plan(argv: &[String]) -> Option<Plan> {
    const VALUED: [&str; 11] = [
        "-b",
        "--body",
        "-F",
        "--body-file",
        "-t",
        "--subject",
        "--match-head-commit",
        "-A",
        "--author-email",
        "-R",
        "--repo",
    ];
    let mut flags: Vec<(String, Option<String>)> = Vec::new();
    let mut positional = Vec::new();
    let mut i = 2;
    while i < argv.len() {
        let a = &argv[i];
        if let Some((k, v)) =
            a.split_once('=').filter(|(k, _)| k.starts_with('-') && VALUED.contains(k))
        {
            flags.push((k.to_owned(), Some(v.to_owned())));
        } else if a.starts_with('-') && VALUED.contains(&a.as_str()) {
            flags.push((a.clone(), argv.get(i + 1).cloned()));
            i += 1;
        } else if a.starts_with('-') {
            flags.push((a.clone(), None));
        } else {
            positional.push(a.clone());
        }
        i += 1;
    }
    let has = |names: &[&str]| flags.iter().any(|(k, _)| names.contains(&k.as_str()));
    let value = |names: &[&str]| {
        flags.iter().rev().find(|(k, _)| names.contains(&k.as_str())).and_then(|(_, v)| v.clone())
    };
    if !has(&["-s", "--squash"]) || has(&["-b", "--body", "-F", "--body-file", "--auto"]) {
        return None;
    }
    let mut repo = value(&["-R", "--repo"]).unwrap_or_default();
    let mut selector = positional.first().cloned().unwrap_or_default();
    let url = PR_URL
        .as_ref()
        .and_then(|r| r.captures(&selector))
        .map(|c| (c[1].to_owned(), c[2].to_owned()));
    if let Some((r, n)) = url {
        repo = r;
        selector = n;
    }
    let selector = selector.trim_start_matches('#');
    if selector.is_empty() || !selector.bytes().all(|b| b.is_ascii_digit()) || !repo.contains('/') {
        return None;
    }
    Some(Plan {
        kind: Kind::PrMerge,
        repo: repo.rsplit("github.com/").next().unwrap_or(&repo).to_owned(),
        number: selector.parse().ok()?,
        pin: value(&["--match-head-commit"]),
    })
}

fn api_plan(argv: &[String]) -> Option<Plan> {
    let mut method = String::new();
    let mut fields = std::collections::HashMap::new();
    let mut path = None;
    let mut i = 1;
    while i < argv.len() {
        let a = argv[i].as_str();
        match a {
            "-X" | "--method" => {
                method = argv.get(i + 1)?.to_uppercase();
                i += 1;
            }
            "-f" | "-F" | "--field" | "--raw-field" => {
                if let Some((k, v)) = argv.get(i + 1)?.split_once('=') {
                    fields.insert(k.to_owned(), v.to_owned());
                }
                i += 1;
            }
            _ if a.starts_with("--method=") => method = a["--method=".len()..].to_uppercase(),
            _ if a.starts_with("--input") => return None,
            _ if a.starts_with("--field=") || a.starts_with("--raw-field=") => {
                if let Some((k, v)) = a.split_once('=').and_then(|(_, kv)| kv.split_once('=')) {
                    fields.insert(k.to_owned(), v.to_owned());
                }
            }
            _ if a.starts_with('-') => {}
            _ => {
                if path.is_none() {
                    path = Some(a.to_owned());
                }
            }
        }
        i += 1;
    }
    let c = API_MERGE.as_ref()?.captures(path.as_deref()?)?;
    if method != "PUT"
        || fields.get("merge_method").map(String::as_str) != Some("squash")
        || fields.contains_key("commit_message")
    {
        return None;
    }
    Some(Plan {
        kind: Kind::Api,
        repo: c[1].to_owned(),
        number: c[2].parse().ok()?,
        pin: fields.get("sha").cloned(),
    })
}

/// Whether this call is a squash merge we may add a message to, and which PR it names.
pub(super) fn plan(argv: &[String]) -> Option<Plan> {
    if argv.len() >= 2 && argv[0] == "pr" && argv[1] == "merge" {
        return pr_merge_plan(argv);
    }
    if argv.first().map(String::as_str) == Some("api")
        && argv.iter().any(|w| API_MERGE.as_ref().is_some_and(|r| r.is_match(w)))
    {
        return api_plan(argv);
    }
    None
}

pub(super) fn apply(argv: &[String], plan: &Plan, body: &str) -> Vec<String> {
    let mut out = argv.to_vec();
    match plan.kind {
        Kind::PrMerge => out.extend(["--body".to_owned(), body.to_owned()]),
        Kind::Api => out.extend(["-f".to_owned(), format!("commit_message={body}")]),
    }
    out
}

pub(super) fn switched_off(value: Option<&str>) -> bool {
    value.is_some_and(|v| matches!(v.to_lowercase().as_str(), "off" | "0" | "false" | "no"))
}

/// The PR as GraphQL returns it; `None` when the commit list is cut short.
pub(super) fn parse_pr(doc: &Value) -> Option<Pr> {
    let repo = doc.get("data")?.get("repository")?;
    let pr = repo.get("pullRequest")?;
    let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
    let commits = pr.get("commits")?;
    let nodes = commits.get("nodes")?.as_array()?;
    if commits.get("totalCount").and_then(Value::as_u64)? > nodes.len() as u64 {
        return None;
    }
    let commits = nodes
        .iter()
        .map(|n| {
            let c = n.get("commit").unwrap_or(&Value::Null);
            Commit {
                headline: s(c, "messageHeadline"),
                body: s(c, "messageBody"),
                authors: c
                    .pointer("/authors/nodes")
                    .and_then(Value::as_array)
                    .map(|a| {
                        a.iter()
                            .map(|a| Author {
                                name: s(a, "name"),
                                email: s(a, "email"),
                                login: a
                                    .pointer("/user/login")
                                    .and_then(Value::as_str)
                                    .map(str::to_owned),
                            })
                            .collect()
                    })
                    .unwrap_or_default(),
            }
        })
        .collect();
    Some(Pr {
        setting: repo
            .get("squashMergeCommitMessage")
            .and_then(Value::as_str)
            .unwrap_or("COMMIT_MESSAGES")
            .to_owned(),
        head: s(pr, "headRefOid"),
        body: s(pr, "body"),
        author: pr.pointer("/author/login").and_then(Value::as_str).unwrap_or("").to_owned(),
        commits,
    })
}

fn caller_env<'a>(call: &'a Call, name: &str) -> Option<String> {
    call.env
        .iter()
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.clone())
        .or_else(|| std::env::var(name).ok())
}

async fn read_pr(call: &Call, repo: &str, number: u64) -> Option<Pr> {
    let (owner, name) = repo.split_once('/')?;
    let mut std_cmd = std::process::Command::new("gh");
    std_cmd.args(["api", "graphql", "-f", &format!("query={QUERY}")]);
    std_cmd.args([
        "-F",
        &format!("owner={owner}"),
        "-F",
        &format!("name={name}"),
        "-F",
        &format!("n={number}"),
    ]);
    crate::github_broker::login_env(&mut std_cmd, None);
    for (k, v) in &call.env {
        std_cmd.env(k, v);
    }
    if let Some(cwd) = &call.cwd {
        std_cmd.current_dir(cwd);
    }
    let mut cmd = tokio::process::Command::from(std_cmd);
    cmd.stdin(std::process::Stdio::null()).kill_on_drop(true);
    let out = tokio::time::timeout(READ_TIMEOUT, cmd.output()).await.ok()?.ok()?;
    if !out.status.success() {
        return None;
    }
    parse_pr(&serde_json::from_slice(&out.stdout).ok()?)
}

/// Add the squash co-authors to `call.args` in place. Fails open: any error leaves it as it came.
pub(super) async fn rewrite(call: &mut Call) {
    if switched_off(caller_env(call, "BOT_COAUTHORS").as_deref()) {
        return;
    }
    let Some(plan) = plan(&call.args) else { return };
    let text =
        caller_env(call, "ACPMUX_BOT_COAUTHORS_FILE").and_then(|p| std::fs::read_to_string(p).ok());
    let people = load(text.as_deref());
    if people.is_empty() {
        return;
    }
    let pr = read_pr(call, &plan.repo, plan.number).await;
    if let Some(body) = message_for(&people, pr.as_ref(), plan.pin.as_deref()) {
        call.args = apply(&call.args, &plan, &body);
    }
}

#[cfg(test)]
#[path = "github_write_coauthors_tests.rs"]
mod tests;
