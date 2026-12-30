use super::*;

pub(crate) enum Command {
    Pull {
        socket: PathBuf,
        local: PathBuf,
        remote: String,
        base: pull::Base,
        /// `--store PLATFORM|default`: the store whose root Bring Back of a candidate refreshes.
        store: Option<String>,
    },
    /// `head_first`: the chat's folder below LOCAL (`""` for LOCAL), as a start-chat copy.
    Push {
        socket: PathBuf,
        local: PathBuf,
        remote: String,
        since_last: bool,
        seed_only: bool,
        head_first: Option<String>,
        /// `--store PLATFORM|default`: the bundle through the content-addressed store.
        store: Option<String>,
    },
    Clone {
        socket: PathBuf,
        repo: String,
        git_ref: Option<String>,
        remote: String,
    },
    /// Keep the Cloud copy as the source, or `undo` that (`promote.rs`). `socket` is needed
    /// to promote, not to undo. `status` (`--status`, Some(`--json`)): only say the folder's row
    /// and its next steps (`promote::status`), changing nothing.
    Promote {
        socket: Option<PathBuf>,
        local: PathBuf,
        remote: String,
        undo: bool,
        /// `--store PLATFORM|default`: the store whose root a promote keeps alive. Not with `undo`.
        store: Option<String>,
        status: Option<bool>,
    },
    /// Transfer to This Mac of a folder this Mac never had (`fetch.rs`).
    Fetch {
        socket: PathBuf,
        local: PathBuf,
        remote: String,
        adopt: bool,
        find_root: bool,
        /// `--store PLATFORM|default`: the store whose root a Bring Back with `adopt` refreshes.
        store: Option<String>,
    },
}

impl Command {
    /// The `--store` it names, configured before it runs ([`sync_cli::store_from_stdin`]).
    pub(crate) fn store(&self) -> Option<&str> {
        match self {
            Self::Pull { store, .. }
            | Self::Push { store, .. }
            | Self::Promote { store, .. }
            | Self::Fetch { store, .. } => store.as_deref(),
            Self::Clone { .. } => None,
        }
    }
}

pub(crate) fn parse(args: &[String]) -> Option<Command> {
    let (action, rest) = args.split_first()?;
    let (mut socket, mut repo, mut git_ref, mut since_last) = (None, None, None, false);
    let (mut or_copy, mut seed_only, mut head_first, mut store) = (false, false, None, None);
    let (mut adopt, mut find_root, mut undo) = (false, false, false);
    let (mut status, mut json) = (false, false);
    let (mut head, mut index, mut work) = (None, None, None);
    let mut positional = Vec::new();
    let mut rest = rest.iter();
    while let Some(arg) = rest.next() {
        match arg.as_str() {
            "--socket" => socket = Some(PathBuf::from(rest.next()?)),
            "--repo" => repo = Some(rest.next()?.clone()),
            "--ref" => git_ref = Some(rest.next()?.clone()),
            "--since-last" => since_last = true,
            "--or-copy" => or_copy = true,
            "--seed-only" => seed_only = true,
            "--adopt" => adopt = true,
            "--find-root" => find_root = true,
            "--undo" => undo = true,
            "--status" => status = true,
            "--json" => json = true,
            "--head-first" => head_first = Some(rest.next()?.clone()),
            "--store" => store = Some(rest.next()?.clone()),
            "--base-head" => head = Some(rest.next()?.clone()),
            "--base-index" => index = Some(rest.next()?.clone()),
            "--base-work" => work = Some(rest.next()?.clone()),
            flag if flag.starts_with('-') => return None,
            value => positional.push(value),
        }
    }
    let absolute = |remote: &str| {
        (remote.starts_with('/') && remote.len() > 1)
            .then(|| remote.trim_end_matches('/').to_string())
    };
    let base = match (head, index, work) {
        (None, None, None) => None,
        (Some(head), Some(index), Some(work))
            if [&head, &index, &work].iter().all(|sha| sync_cli::is_sha(sha)) =>
        {
            Some(SeedBase { head, index, work, stash: None, stash_known: false })
        }
        _ => return None,
    };
    let plain = repo.is_none() && git_ref.is_none();
    if head_first.is_some() && (action != "push" || since_last) {
        return None;
    }
    // `--store` on what sends or keeps a store root alive; never on `--undo`, which keeps none.
    if store.is_some()
        && (undo || !matches!(action.as_str(), "push" | "pull" | "fetch" | "promote"))
    {
        return None;
    }
    if ((undo || status) && action != "promote")
        || (json && !status)
        || (undo && status)
        || (status && store.is_some())
    {
        return None;
    }
    match (action.as_str(), positional.as_slice()) {
        ("pull", [local, remote]) if plain && !since_last && !adopt && !find_root => {
            Some(Command::Pull {
                socket: socket?,
                local: PathBuf::from(local),
                remote: absolute(remote)?,
                base: match (base, or_copy) {
                    (Some(_), true) => return None,
                    (Some(base), false) => pull::Base::Given(base),
                    (None, true) => pull::Base::RecordOrCopy,
                    (None, false) => pull::Base::Record,
                },
                store,
            })
        }
        _ if base.is_some() || or_copy => None,
        ("promote", [local, remote])
            if plain && !since_last && !seed_only && !adopt && !find_root =>
        {
            if !undo && !status && socket.is_none() {
                return None;
            }
            Some(Command::Promote {
                socket,
                local: PathBuf::from(local),
                remote: absolute(remote)?,
                undo,
                store,
                status: status.then_some(json),
            })
        }
        ("fetch", [local, remote]) if plain && !since_last && !seed_only => Some(Command::Fetch {
            socket: socket?,
            local: PathBuf::from(local),
            remote: absolute(remote)?,
            adopt,
            find_root,
            store,
        }),
        _ if adopt || find_root => None,
        ("push", [local, remote]) if plain && !(seed_only && since_last) => Some(Command::Push {
            socket: socket?,
            local: PathBuf::from(local),
            remote: absolute(remote)?,
            since_last,
            seed_only,
            head_first,
            store,
        }),
        _ if seed_only => None,
        ("clone", [remote]) if !since_last => {
            let repo = repo.filter(|repo| repo.split('/').count() == 2)?;
            Some(Command::Clone { socket: socket?, repo, git_ref, remote: absolute(remote)? })
        }
        _ => None,
    }
}
