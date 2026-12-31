//! `cmux theme install|update|remove|installed` and `cmux snippet ...`:
//! community themes and snippets from git repositories, the two no-code
//! tiers beside extensions (plugins).
//!
//! A reference is `[https://]HOST/OWNER/REPO[/PATH][@REF]`, as for
//! `cmux apps install`. No ref follows releases: the newest version tag
//! (`1.2.0` or `v1.2.0`, a release's tag), else the default branch. The ref
//! resolves to a 40-hex commit (`git ls-remote`), that one commit is
//! fetched shallow into a scratch repository (any https host; no checkout,
//! no hooks, no filters), and only the files the tier installs are read out
//! of it (`git cat-file`). The format and the apply are cmux_customize's
//! `community` module: one library entry, one generation, undone with
//! `remove`, `cmux customize library off` or `cmux customize rollback`.
//!
//! Before anything is written, one line says what it is and that no code
//! runs; a terminal asks, anything else needs `--yes`.
//!
//! An install applies: the theme's `use` file becomes `appearance.themeFile`
//! (a snippet's settings and stylesheets take effect), so the look changes
//! at once, and `remove` puts back what was there. Two other spellings of
//! the same install land here, so a theme repository is one command whatever
//! the person (or the page they copied it from) typed:
//!
//! - `cmux apps install HOST/OWNER/REPO[@REF]`, the line cmux.com's install
//!   page shows for every listing, when that repository is a theme or a
//!   snippet (its marker file at the path) rather than an extension;
//! - `cmux theme import HOST/OWNER/REPO[@REF]`, `import` given a repository
//!   instead of a file.

use std::io::{IsTerminal, Write as _};
use std::path::Path;

use cmux_customize::Customize;
use cmux_customize::community::{self, Receipt, Tier};
use serde_json::{Value, json};

use crate::host::{GlobalArgs, OutputMode};

pub(super) const THEME_USAGE: &str = "\
  cmux theme install HOST/OWNER/REPO[/PATH][@REF] [--yes]   a community theme from a git repository
  cmux theme update [ID|REF] [--yes]                 follow new releases (every installed theme with none)
  cmux theme remove ID|REF                            take it out; what was under it comes back
  cmux theme installed                                community themes and where they came from";

const SNIPPET_USAGE: &str = "\
cmux snippet: small no-code customizations (a few settings, a stylesheet) from git repositories.
  cmux snippet install HOST/OWNER/REPO[/PATH][@REF] [--yes]
  cmux snippet update [ID|REF] [--yes]
  cmux snippet remove ID|REF
  cmux snippet installed
A snippet repository has cmux-snippet.json at its root; a theme repository cmux-theme.json.";

/// The verbs `cmux theme` hands to this module.
pub(super) const THEME_VERBS: &[&str] = &["install", "update", "remove", "uninstall", "installed"];

/// The registry repository's lists (contract A): listed = reviewed.
pub(super) const REGISTRY_REPO: &str = "https://github.com/manaflow-ai/cmux-extensions.git";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Request {
    Install { reference: String, yes: bool },
    Update { which: Option<String>, yes: bool },
    Remove { which: String },
    Installed,
    Help,
}

/// Where `cmux apps install REF` or `cmux theme import REF` goes when REF is
/// a repository: `scope` names the tier when the words already say it
/// (`theme import`), else the repository's marker decides (`apps install`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Routed {
    pub scope: Option<Tier>,
    pub reference: String,
    pub yes: bool,
}

/// `apps install REF [--yes]` or `theme import REF [--yes]` with REF a
/// repository reference (and, for `import`, no file of that name): the
/// install it may be. `None` leaves the words to their own command: a local
/// app id, a file, or any other flag.
pub(super) fn routed(words: &[String], is_file: impl Fn(&str) -> bool) -> Option<Routed> {
    let (scope, rest) = words.split_first()?;
    let (verb, args) = rest.split_first()?;
    let scope = match (scope.as_str(), verb.as_str()) {
        ("apps", "install") => None,
        ("theme", "import") => Some(Tier::Theme),
        _ => return None,
    };
    let mut yes = false;
    let mut positional = Vec::new();
    for arg in args {
        match arg.as_str() {
            "--yes" | "-y" => yes = true,
            "--json" => {}
            flag if flag.starts_with('-') => return None,
            _ => positional.push(arg),
        }
    }
    let [reference] = positional.as_slice() else { return None };
    if scope.is_some() && is_file(reference) {
        return None;
    }
    RepoRef::parse(reference).ok()?;
    Some(Routed { scope, reference: (*reference).clone(), yes })
}

/// The repository an "Open in cmux" link installs:
/// `<scheme>://apps/install?repo=HOST/OWNER/REPO[/PATH][&commit=SHA]`, the
/// link cmux.com's install page opens, as `HOST/OWNER/REPO[/PATH][@SHA]`.
/// The scheme is any cmux build's (`cmux`, `cmux-dev`, `cmux-nightly`, ...).
/// A link carries nothing else that is used: any other parameter, a user, a
/// port or a fragment is refused, so a link can never pass `--yes` or a flag.
pub fn link_reference(link: &str) -> Result<String, String> {
    link_reference_at(link, "apps")
}

/// [`link_reference`] for the link of one kind of install: `apps` (an
/// extension, theme or snippet) or `setups` (a setup repo,
/// `<scheme>://setups/install?repo=...&commit=...`, from a cmux.com setup page).
pub fn link_reference_at(link: &str, kind: &str) -> Result<String, String> {
    let bad = |why: &str| Err(format!("{link}: {why}"));
    let Some((scheme, rest)) = link.split_once("://") else {
        return bad("not a cmux link");
    };
    let scheme = scheme.to_ascii_lowercase();
    if !(scheme == "cmux" || scheme.starts_with("cmux-"))
        || !scheme.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
    {
        return bad("not a cmux link");
    }
    if rest.contains('#') {
        return bad("a link to install has no fragment");
    }
    let (location, query) = rest.split_once('?').unwrap_or((rest, ""));
    let install = format!("{kind}/install");
    if !location.eq_ignore_ascii_case(&install)
        && !location.eq_ignore_ascii_case(&format!("{install}/"))
    {
        return bad(&format!("not an install link (<scheme>://{install}?repo=HOST/OWNER/REPO)"));
    }
    let (mut repo, mut commit) = (None, None);
    for pair in query.split('&').filter(|pair| !pair.is_empty()) {
        let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
        let value = percent_decode(value).ok_or_else(|| format!("{link}: {key} is not text"))?;
        let slot = match key {
            "repo" => &mut repo,
            "commit" => &mut commit,
            other => return bad(&format!("an install link has no {other} parameter")),
        };
        if slot.replace(value).is_some() {
            return bad(&format!("{key} is given twice"));
        }
    }
    let Some(repo) = repo else { return bad("the link names no repo") };
    if repo.contains('@') {
        return bad("the repo names a ref; a link pins one with commit=");
    }
    let reference = match commit {
        Some(commit) if commit.len() == 40 && commit.chars().all(|c| c.is_ascii_hexdigit()) => {
            format!("{repo}@{}", commit.to_ascii_lowercase())
        }
        Some(_) => return bad("commit is not a 40-hex commit"),
        None => repo,
    };
    RepoRef::parse(&reference).map_err(|why| format!("{link}: {why}"))?;
    Ok(reference)
}

/// `%XX` escapes (and `+` as a space, which no reference has) taken out; None
/// for a bad escape or text that is not UTF-8.
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

fn percent_decode(text: &str) -> Option<String> {
    let mut rest = text.as_bytes();
    let mut out = Vec::with_capacity(rest.len());
    while let Some((&byte, tail)) = rest.split_first() {
        match byte {
            b'%' => {
                let (&hi, after_hi) = tail.split_first()?;
                let (&lo, after_lo) = after_hi.split_first()?;
                out.push((hex_nibble(hi)? << 4) | hex_nibble(lo)?);
                rest = after_lo;
            }
            b'+' => {
                out.push(b' ');
                rest = tail;
            }
            _ => {
                out.push(byte);
                rest = tail;
            }
        }
    }
    String::from_utf8(out).ok()
}

/// `cmux [globals] apps install-link URL [--json]` as `apps install REF`:
/// `Some(Ok(args))` with the words rewritten, `Some(Err(why))` for a link
/// that is not one, `None` for any other command. `--yes` and other flags
/// are refused: whoever opens a link sees the card first.
pub fn install_link(args: &[String]) -> Option<Result<Vec<String>, String>> {
    let (_, words) = crate::host::parse_globals(args).ok()?;
    if words.first().map(String::as_str) != Some("apps")
        || words.get(1).map(String::as_str) != Some("install-link")
    {
        return None;
    }
    let tail: Vec<&String> = words.iter().skip(2).filter(|w| *w != "--json").collect();
    let [link] = tail.as_slice() else {
        return Some(Err("usage: cmux apps install-link '<scheme>://apps/install?repo=HOST/OWNER/REPO&commit=SHA'".into()));
    };
    if link.starts_with('-') {
        return Some(Err(format!("apps install-link does not take {link}")));
    }
    let reference = match link_reference(link) {
        Ok(reference) => reference,
        Err(why) => return Some(Err(why)),
    };
    // The verb and the link change in place; the globals before them stay.
    let verb = args.iter().position(|w| w == "install-link")?;
    let mut rewritten = args.to_vec();
    *rewritten.get_mut(verb)? = "install".to_owned();
    let at = rewritten.iter().position(|w| w == *link)?;
    *rewritten.get_mut(at)? = reference;
    Some(Ok(rewritten))
}

/// `cmux apps install REF` / `cmux theme import REF` for a theme or snippet
/// repository: the community install (which applies). An extension's
/// repository, or a probe that cannot tell, goes on to `cmux apps install`.
fn run_routed(args: &[String]) -> Option<i32> {
    let (mut global, words) = crate::host::parse_globals(args).ok()?;
    let routed = routed(&words, |text| Path::new(text).exists())?;
    if words.iter().any(|word| word == "--json") {
        global.output = OutputMode::Json;
    }
    let git = Git::network();
    let tier = match routed.scope {
        Some(tier) => tier,
        None => {
            let reference = RepoRef::parse(&routed.reference).ok()?;
            git.tier_of(&reference).ok().flatten()?
        }
    };
    let customize = match Customize::from_env() {
        Ok(customize) => customize,
        Err(error) => return Some(fail(&global, error.code(), error.to_string(), None)),
    };
    let request = Request::Install { reference: routed.reference, yes: routed.yes };
    Some(run(&global, &customize, &git, tier, request, &mut Consent::Terminal))
}

/// `cmux [globals] theme|snippet VERB ...` for this module's verbs.
pub fn run_if_requested(args: &[String]) -> Option<i32> {
    if let Some(code) = run_routed(args) {
        return Some(code);
    }
    let (mut global, words) = crate::host::parse_globals(args).ok()?;
    let (scope, rest) = words.split_first()?;
    let tier = match scope.as_str() {
        "theme" if rest.first().is_some_and(|verb| THEME_VERBS.contains(&verb.as_str())) => {
            Tier::Theme
        }
        "snippet" | "snippets" => Tier::Snippet,
        _ => return None,
    };
    let rest: Vec<String> = rest
        .iter()
        .filter(|word| {
            let json = *word == "--json";
            if json {
                global.output = OutputMode::Json;
            }
            !json
        })
        .cloned()
        .collect();
    let usage = if tier == Tier::Theme { THEME_USAGE } else { SNIPPET_USAGE };
    let request = match parse(&rest) {
        Ok(request) => request,
        Err(what) => {
            return Some(crate::host::scope_usage_failure(
                global.output,
                tier.name(),
                &what,
                usage,
            ));
        }
    };
    if request == Request::Help {
        println!("{usage}");
        return Some(0);
    }
    let customize = match Customize::from_env() {
        Ok(customize) => customize,
        Err(error) => return Some(fail(&global, error.code(), error.to_string(), None)),
    };
    let git = Git::network();
    Some(run(&global, &customize, &git, tier, request, &mut Consent::Terminal))
}

pub(super) fn parse(words: &[String]) -> Result<Request, String> {
    let Some((verb, args)) = words.split_first() else { return Ok(Request::Help) };
    let yes = args.iter().any(|w| w == "--yes" || w == "-y");
    let positional: Vec<&String> = args.iter().filter(|w| !w.starts_with('-')).collect();
    if let Some(flag) =
        args.iter().find(|w| w.starts_with('-') && !matches!(w.as_str(), "--yes" | "-y"))
    {
        return Err(format!("{verb} does not take {flag}"));
    }
    let one = |what: &str| -> Result<String, String> {
        match positional.as_slice() {
            [one] => Ok((*one).clone()),
            [] => Err(format!("{verb} takes {what}")),
            _ => Err(format!("{verb} takes one {what}")),
        }
    };
    Ok(match verb.as_str() {
        "install" | "add" => {
            Request::Install { reference: one("a repository (HOST/OWNER/REPO[@REF])")?, yes }
        }
        "update" | "upgrade" => match positional.as_slice() {
            [] => Request::Update { which: None, yes },
            _ => Request::Update { which: Some(one("ID or reference")?), yes },
        },
        "remove" | "uninstall" => Request::Remove { which: one("ID or reference")? },
        "installed" | "list" | "ls" if positional.is_empty() => Request::Installed,
        "-h" | "--help" | "help" => Request::Help,
        other => return Err(format!("unknown verb {other:?}")),
    })
}

/// How a terminal says yes to the card.
pub(super) enum Consent {
    /// Ask on the terminal when stdin is one; refuse otherwise.
    Terminal,
    /// Tests: answer this.
    #[cfg(test)]
    Answer(bool),
}

impl Consent {
    fn ask(&mut self, card: &str, global: &GlobalArgs) -> bool {
        match self {
            Consent::Terminal => {
                if global.output != OutputMode::Human || !std::io::stdin().is_terminal() {
                    return false;
                }
                eprint!("{card}\nContinue? [y/N] ");
                let _ = std::io::stderr().flush();
                let mut line = String::new();
                std::io::stdin().read_line(&mut line).is_ok()
                    && matches!(line.trim().to_ascii_lowercase().as_str(), "y" | "yes")
            }
            #[cfg(test)]
            Consent::Answer(answer) => *answer,
        }
    }
}

fn fail(global: &GlobalArgs, code: &str, message: String, details: Option<Value>) -> i32 {
    let mut error = json!({ "code": code, "message": message });
    if let (Some(details), Some(map)) = (details, error.as_object_mut()) {
        map.insert("details".to_owned(), details);
    }
    crate::host::print_local_error(&error, global.output, 1)
}

fn ok(global: &GlobalArgs, value: &Value, human: &str) -> i32 {
    match global.output {
        OutputMode::Json | OutputMode::JsonLines => {
            crate::host::print_local_success(value, global.output)
        }
        OutputMode::Quiet => 0,
        OutputMode::Human => {
            println!("{}", human.trim_end());
            0
        }
    }
}

/// `cmux theme check DIR` on a theme or snippet repository folder: the
/// marker, every theme file, the art (type, size and count), and the font
/// pack (license, license text, each face's type and size, each face key).
pub fn check_dir(global: &GlobalArgs, dir: &Path) -> i32 {
    match community::read_package(dir) {
        Ok(package) => {
            let mut human = format!(
                "{}: {} {} is fine; theme files: {}; {} images",
                dir.display(),
                package.tier.name(),
                package.id,
                package.themes.join(", "),
                package.art.images.len()
            );
            if !package.art.applied.is_empty() {
                human.push_str(&format!("\n  applied: {}", package.art.applied.join(", ")));
            }
            if !package.fonts.files.is_empty() {
                human.push_str(&format!(
                    "; {} font files ({})",
                    package.fonts.files.len(),
                    package.fonts.license.as_deref().unwrap_or_default()
                ));
            }
            if !package.art.pending.is_empty() {
                human.push_str(&format!(
                    "\n  not applied yet (no cmux setting): {}",
                    package.art.pending.join(", ")
                ));
            }
            let value = json!({
                "ok": true,
                "tier": package.tier.name(),
                "id": package.id,
                "themes": package.themes,
                "images": package.art.images,
                "applied": package.art.applied,
                "fonts": package.fonts.files,
                "fontLicense": package.fonts.license,
                "pending": package.art.pending,
            });
            ok(global, &value, &human)
        }
        Err(error) => fail(global, "community.invalid", error.to_string(), None),
    }
}

pub(super) fn run(
    global: &GlobalArgs,
    customize: &Customize,
    git: &Git,
    tier: Tier,
    request: Request,
    consent: &mut Consent,
) -> i32 {
    let now = crate::customize::now_ms();
    match request {
        Request::Help => 0,
        Request::Installed => match customize.community(Some(tier)) {
            Ok(installed) => {
                let mut human = String::new();
                if installed.is_empty() {
                    human = format!("no community {}s installed\n", tier.name());
                }
                for receipt in &installed {
                    human.push_str(&format!(
                        "{}  {}  {}@{}  (library entry {})\n",
                        receipt.id,
                        receipt.name,
                        receipt.reference,
                        receipt.tag.clone().unwrap_or_else(|| short(&receipt.commit).to_owned()),
                        receipt.entry
                    ));
                }
                ok(global, &json!({ "installed": installed }), &human)
            }
            Err(error) => fail(global, error.code(), error.to_string(), None),
        },
        Request::Remove { which } => match customize.community_remove(tier, &which, "cli", now) {
            Ok((receipt, change)) => {
                let human = format!(
                    "removed {} {} ({}); what was under it is back",
                    tier.name(),
                    receipt.id,
                    receipt.reference
                );
                ok(global, &json!({ "removed": receipt, "change": change }), &human)
            }
            Err(error) => fail(global, error.code(), error.to_string(), None),
        },
        Request::Install { reference, yes } => {
            let reference = match RepoRef::parse(&reference) {
                Ok(reference) => reference,
                Err(why) => return fail(global, "community.reference", why, None),
            };
            match install(global, customize, git, tier, &reference, None, yes, consent, now) {
                Ok((value, human)) => ok(global, &value, &human),
                Err(failure) => failure.print(global),
            }
        }
        Request::Update { which, yes } => {
            let targets = match &which {
                Some(which) => customize.community_find(tier, which).map(|r| vec![r]),
                None => customize.community(Some(tier)),
            };
            let targets = match targets {
                Ok(targets) => targets,
                Err(error) => return fail(global, error.code(), error.to_string(), None),
            };
            let mut results = Vec::new();
            let mut human = String::new();
            if targets.is_empty() {
                human = format!("no community {}s installed\n", tier.name());
            }
            for receipt in targets {
                let reference = match RepoRef::parse(&receipt.reference) {
                    Ok(reference) => RepoRef { git_ref: receipt.git_ref.clone(), ..reference },
                    Err(why) => return fail(global, "community.reference", why, None),
                };
                match install(
                    global,
                    customize,
                    git,
                    tier,
                    &reference,
                    Some(&receipt),
                    yes,
                    consent,
                    now,
                ) {
                    Ok((value, line)) => {
                        human.push_str(&line);
                        human.push('\n');
                        results.push(value);
                    }
                    Err(failure) => return failure.print(global),
                }
            }
            ok(global, &json!({ "updated": results }), &human)
        }
    }
}

pub(super) struct Failure {
    code: &'static str,
    message: String,
    details: Option<Value>,
}

impl Failure {
    fn new(code: &'static str, message: impl Into<String>) -> Failure {
        Failure { code, message: message.into(), details: None }
    }

    fn print(self, global: &GlobalArgs) -> i32 {
        fail(global, self.code, self.message, self.details)
    }
}

impl From<cmux_customize::Error> for Failure {
    fn from(error: cmux_customize::Error) -> Failure {
        Failure::new(error.code(), error.to_string())
    }
}

/// Installs `reference`, or updates the install `previous` names.
#[allow(clippy::too_many_arguments)]
fn install(
    global: &GlobalArgs,
    customize: &Customize,
    git: &Git,
    tier: Tier,
    reference: &RepoRef,
    previous: Option<&Receipt>,
    yes: bool,
    consent: &mut Consent,
    now: u64,
) -> Result<(Value, String), Failure> {
    let resolved = git.resolve(reference).map_err(|why| Failure::new("community.fetch", why))?;
    if let Some(previous) = previous.filter(|p| p.commit == resolved.commit) {
        let line =
            format!("{} {} is up to date ({})", tier.name(), previous.id, short(&previous.commit));
        return Ok((
            json!({ "id": previous.id, "commit": previous.commit, "changed": false }),
            line,
        ));
    }
    let staged = tempfile::tempdir().map_err(|e| Failure::new("community.io", e.to_string()))?;
    let sha256 = git
        .fetch_files(reference, &resolved.commit, staged.path())
        .map_err(|why| Failure::new("community.fetch", why))?;
    let package = community::read_package(staged.path())?;
    if package.tier != tier {
        return Err(Failure::new(
            "community.tier",
            format!(
                "{} is a {}, not a {}: `cmux {} install {}`",
                reference.canonical(),
                package.tier.name(),
                tier.name(),
                package.tier.name(),
                reference.reference()
            ),
        ));
    }
    community::check_id(&package, &reference.owner)?;
    community::check_engines(&package, crate::host::release_version())?;
    let receipt = Receipt {
        tier,
        id: package.id.clone(),
        name: package.name.clone(),
        entry: package.profile.name.clone(),
        reference: reference.canonical(),
        repository: reference.repository_url(),
        git_ref: reference.git_ref.clone(),
        commit: resolved.commit,
        tag: resolved.tag,
        version: package.version.clone(),
        sha256,
        installed_ms: now,
    };
    let reviewed = git.reviewed(tier, reference);
    let verb = if previous.is_some() { "Update" } else { "Install" };
    let card = community::card(verb, &package, &receipt, reviewed);
    if !yes && !consent.ask(&card, global) {
        return Err(Failure {
            code: "community.needs_consent",
            message: format!("{card}\nNothing was changed. Pass --yes to {}.", verb.to_lowercase()),
            details: Some(
                json!({ "card": card, "reviewed": reviewed, "reference": reference.reference() }),
            ),
        });
    }
    let change =
        customize.community_put(&package, receipt.clone(), previous.is_none(), "cli", now)?;
    let mut human = format!(
        "{} {} {} ({} @ {})",
        if previous.is_some() { "updated" } else { "installed" },
        tier.name(),
        package.name,
        receipt.reference,
        receipt.tag.clone().unwrap_or_else(|| short(&receipt.commit).to_owned())
    );
    if tier == Tier::Theme {
        // The install picked it: say so, so nobody runs `theme use` to apply it.
        if let Some(active) = package
            .profile
            .settings
            .get(cmux_config::theme_file::SETTING_KEY)
            .and_then(Value::as_str)
        {
            human.push_str(&format!("; in use now: {active}"));
            let others: Vec<&String> = package.themes.iter().filter(|t| *t != active).collect();
            if let Some(other) = others.first() {
                human.push_str(&format!(" (`cmux theme use {other}` for another)"));
            }
        }
        human.push_str(&format!("; theme files: {}", package.themes.join(", ")));
        if !package.art.images.is_empty() {
            human.push_str(&format!("; {} images", package.art.images.len()));
        }
        if !package.art.applied.is_empty() {
            human.push_str(&format!("\n  applied: {}", package.art.applied.join(", ")));
        }
        if !package.fonts.files.is_empty() {
            human.push_str(&format!("; {} font files", package.fonts.files.len()));
        }
        if !package.art.pending.is_empty() {
            human.push_str(&format!(
                "\n  not applied yet (no cmux setting): {}",
                package.art.pending.join(", ")
            ));
        }
    }
    human.push_str(&format!(
        "\n  undo: cmux {} remove {}   (or cmux customize library off {})",
        tier.name(),
        package.id,
        receipt.entry
    ));
    let value = json!({
        "card": card,
        "reviewed": reviewed,
        "changed": true,
        "receipt": receipt,
        "themes": package.themes,
        "images": package.art.images.len(),
        "applied": package.art.applied,
        "fonts": package.fonts.files.len(),
        "pending": package.art.pending,
        "change": change,
    });
    Ok((value, human))
}

fn short(commit: &str) -> &str {
    commit.get(..7).unwrap_or(commit)
}

mod git;
pub(super) use git::{Git, RepoRef};
#[cfg(test)]
use git::{Resolved, listed, resolve_in};

#[cfg(test)]
#[path = "community/tests.rs"]
mod tests;
