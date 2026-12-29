use super::*;

pub(crate) const USAGE: &str = "usage: cmux link memory pull|propose|push --head https://HOST|DIR [--home DIR] [--record DIR] [--user NAME|UID] [--device NAME]\n       cmux link memory plan [--home DIR] [--folder DIR]... [--ledger FILE] [--json]";

pub(crate) fn user_ids(name: &str) -> anyhow::Result<(u32, u32, PathBuf)> {
    let c = std::ffi::CString::new(name)?;
    // SAFETY: getpwnam/getpwuid answer a static record or null; read at once.
    let entry = unsafe {
        match name.parse::<u32>() {
            Ok(uid) => libc::getpwuid(uid),
            Err(_) => libc::getpwnam(c.as_ptr()),
        }
    };
    if entry.is_null() {
        bail!("no user {name}");
    }
    // SAFETY: a non-null passwd record from libc.
    let entry = unsafe { &*entry };
    // SAFETY: pw_dir is a C string in that record.
    let home = unsafe { std::ffi::CStr::from_ptr(entry.pw_dir) };
    Ok((entry.pw_uid, entry.pw_gid, PathBuf::from(home.to_string_lossy().into_owned())))
}

pub(crate) fn hostname() -> String {
    let mut buffer = [0u8; 256];
    // SAFETY: a buffer of its length.
    if unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) } != 0 {
        return "unknown".to_string();
    }
    let end = buffer.iter().position(|byte| *byte == 0).unwrap_or(buffer.len());
    String::from_utf8_lossy(buffer.get(..end).unwrap_or_default()).into_owned()
}

/// `cmux link memory ...`: one JSON line on stdout; exit 2 on a usage error,
/// 1 on a refusal or failure (a machine's start then starts no session).
pub fn run(args: &[String]) -> i32 {
    if matches!(args.first().map(String::as_str), None | Some("-h" | "--help" | "help")) {
        println!("{USAGE}");
        return i32::from(args.is_empty()) * 2;
    }
    match run_inner(args) {
        Ok(value) => {
            println!("{value}");
            0
        }
        Err(error) if error.to_string().starts_with("usage") => {
            eprintln!("{error}");
            2
        }
        Err(error) => {
            println!("{}", json!({"ok": false, "error": format!("{error:#}")}));
            1
        }
    }
}

pub(crate) fn run_inner(args: &[String]) -> anyhow::Result<serde_json::Value> {
    let verb = args.first().map(String::as_str).unwrap_or_default();
    if verb == "plan" {
        return plan::run(args.get(1..).unwrap_or_default());
    }
    if !matches!(verb, "pull" | "propose" | "push") {
        bail!("{USAGE}");
    }
    let mut flags: BTreeMap<&str, &str> = BTreeMap::new();
    let mut rest = args.iter().skip(1);
    while let Some(flag) = rest.next() {
        let name = flag.as_str();
        if !matches!(name, "--head" | "--home" | "--record" | "--user" | "--device") {
            bail!("{USAGE}");
        }
        let value = rest.next().with_context(|| format!("usage: {name} needs a value"))?;
        flags.insert(name, value);
    }
    let head_arg = flags
        .get("--head")
        .map(|head| (*head).to_string())
        .or_else(|| std::env::var("CMUX_AGENT_HOME_HEAD").ok().filter(|head| !head.is_empty()))
        .context("no head: pass --head https://HOST (the AgentHome service) or --head DIR, or set CMUX_AGENT_HOME_HEAD")?;
    let (user, user_home) = match flags.get("--user") {
        Some(name) => {
            let (uid, gid, home) = user_ids(name)?;
            (Some((uid, gid)), Some(home))
        }
        None => (None, None),
    };
    let home = flags
        .get("--home")
        .map(PathBuf::from)
        .or(user_home)
        .or_else(|| std::env::var_os("HOME").map(PathBuf::from))
        .context("no home folder")?;
    // SAFETY: geteuid has no preconditions.
    let root = unsafe { libc::geteuid() } == 0;
    let record = match flags.get("--record") {
        Some(record) => PathBuf::from(record),
        None if root => PathBuf::from(ROOT_RECORD),
        None => cmux_tui_platform::platform::workspace_state_dir()
            .context("no state folder; pass --record DIR")?
            .join("agent-home"),
    };
    if root && user.is_none() && !flags.contains_key("--user") && record == Path::new(ROOT_RECORD) {
        bail!("usage: as root, name the agent user with --user");
    }
    let dir_head;
    let http_head;
    let head: &dyn Head = if http::is_url(&head_arg) {
        let origin = http::origin_of(&head_arg)?;
        // The person named this host (`--head` or the environment).
        cmux_egress::allow_named(&origin);
        let capability =
            std::env::var("CMUX_AGENT_HOME_CAPABILITY").ok().filter(|value| !value.is_empty());
        // Root is a Cloud machine: with no capability (its own install
        // token) it pulls the user-wide files only.
        http_head =
            http::HttpHead::new(&origin, &agent_home_token()?, root, capability.as_deref())?;
        &http_head
    } else {
        dir_head = DirHead { root: PathBuf::from(&head_arg) };
        &dir_head
    };
    let ctx = Ctx {
        home,
        user,
        record: RecordStore { root: record },
        head,
        device: flags.get("--device").map(|device| (*device).to_string()).unwrap_or_else(hostname),
        machine: root,
        #[cfg(test)]
        race: None,
    };
    let outcome = match verb {
        "pull" => pull(&ctx)?,
        "propose" => propose(&ctx)?,
        _ => push(&ctx)?,
    };
    let mut value = serde_json::to_value(outcome)?;
    if let Some(object) = value.as_object_mut() {
        object.insert("ok".into(), json!(true));
        object.insert("verb".into(), json!(verb));
    }
    Ok(value)
}

/// The bearer token for the `AgentHome` service: `CMUX_AGENT_HOME_TOKEN`,
/// else `CMUX_CLOUD_ACCESS_TOKEN`, else the signed-in cmux login's.
pub(crate) fn agent_home_token() -> anyhow::Result<String> {
    for name in ["CMUX_AGENT_HOME_TOKEN", "CMUX_CLOUD_ACCESS_TOKEN"] {
        if let Ok(token) = std::env::var(name)
            && !token.trim().is_empty()
        {
            return Ok(token.trim().to_string());
        }
    }
    crate::host::app_access_token().map_err(|error| {
        anyhow::anyhow!(
            "no AgentHome token: set CMUX_AGENT_HOME_TOKEN or sign in to cmux ({error})"
        )
    })
}
