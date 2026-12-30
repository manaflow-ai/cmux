use super::*;
use std::collections::BTreeSet;
use std::fs;

struct Fixture(PathBuf);

impl Fixture {
    fn new() -> Self {
        Self::new_in(&std::env::temp_dir())
    }

    fn new_in(base: &Path) -> Self {
        let root = base.join(format!("acpmux-bwrap-test-{}", uuid::Uuid::now_v7()));
        fs::create_dir_all(&root).unwrap();
        Self(fs::canonicalize(root).unwrap())
    }

    /// A fixture for a test that plans against this host's real `/proc/self/mountinfo`: in the
    /// first folder the host shows at one path only. A CI runner that binds its own TMP folder
    /// over `/tmp` (`/var/lib/cmux-gha-runner/tmp/runner2` is also `/tmp`) shows every folder
    /// under `/tmp` twice, and the plan rightly refuses it ("is also visible at"); the alias
    /// rule itself is tested on fixed mountinfo (`aliases_tests.rs`). No folder that the host
    /// shows once is a failure with every refusal, never a skip.
    fn real() -> Self {
        let mut bases = vec![std::env::temp_dir()];
        // The test binary's target folder (`target/debug/deps/..`), then the HOME's cache.
        if let Some(target) = std::env::current_exe()
            .ok()
            .and_then(|exe| exe.ancestors().nth(3).map(Path::to_path_buf))
        {
            bases.push(target.join("tmp"));
        }
        if let Some(home) = std::env::var_os("HOME") {
            bases.push(PathBuf::from(home).join(".cache"));
        }
        // A runner that shows all of its own folders twice still has these once.
        bases
            .extend(["/var/tmp", "/dev/shm"].map(PathBuf::from).into_iter().filter(|p| p.is_dir()));
        let mountinfo = fs::read_to_string("/proc/self/mountinfo").unwrap();
        let mut refusals = Vec::new();
        for base in bases {
            let probe = Self::new_in(&base);
            let paths = probe.create_paths();
            match plan(&paths, &[], &mountinfo, &strings(&["true"])) {
                Ok(_) => {
                    drop(probe);
                    return Self::new_in(&base);
                }
                Err(why) => refusals.push(format!("{}: {why}", base.display())),
            }
        }
        panic!("no folder this host shows at one path only: {}", refusals.join("; "));
    }

    fn paths(&self) -> Paths {
        Paths {
            cwd: self.0.join("home/session with spaces"),
            tmp: self.0.join("spawn-tmp"),
            home: self.0.join("home"),
            claude_tmp_project: self.0.join("claude-scratch/session"),
            claude_project: self.0.join("home/.claude/projects/session"),
        }
    }

    /// Stops after creating the fixed four writable roots and memory.
    fn create_paths(&self) -> Paths {
        let p = self.paths();
        for dir in [&p.cwd, &p.tmp, &p.claude_tmp_project, &p.claude_project] {
            fs::create_dir_all(dir).unwrap();
        }
        fs::create_dir(p.claude_project.join("memory")).unwrap();
        p
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn strings(args: &[&str]) -> Vec<String> {
    args.iter().map(|s| (*s).to_owned()).collect()
}

fn optional_skip(reason: &Unavailable, required: bool) -> bool {
    !required && matches!(reason, Unavailable::NotInstalled | Unavailable::UserNamespacesRestricted)
}

/// The child-side loop ends after the finite source descriptor list.
fn inherit_fds(child: &mut tokio::process::Command, fds: &[OwnedFd]) {
    let raw: Vec<_> = fds.iter().map(AsRawFd::as_raw_fd).collect();
    // SAFETY: only async-signal-safe fcntl calls run before exec; the caller
    // retains ownership of the live descriptors until spawn returns.
    unsafe {
        child.pre_exec(move || {
            for fd in &raw {
                if libc::fcntl(*fd, libc::F_SETFD, 0) == -1 {
                    return Err(io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
}

#[test]
fn plan_refuses_bind_mounts_under_each_writable_root() {
    let fixture = Fixture::new();
    let paths = fixture.create_paths();
    for root in [&paths.cwd, &paths.tmp, &paths.claude_tmp_project, &paths.claude_project] {
        // The source is separate from memory and read denials, so only
        // the writable-folder mount check can reject this alias.
        let point = root.join("cache");
        let encode = |p: &Path| p.to_str().unwrap().replace(' ', "\\040");
        let info = format!(
            "1 0 8:1 / / rw - ext4 root rw\n2 1 8:1 {} {} rw - ext4 root rw\n",
            encode(&root.join(".git/hooks")),
            encode(&point)
        );
        let error =
            plan_with_mount_id(&paths, &[], &info, &strings(&["true"]), |_| Ok(1)).unwrap_err();
        assert!(
            error.contains(&format!(
                "{} is also visible at {}",
                root.join(".git/hooks").display(),
                point.display()
            )),
            "{error}"
        );
    }
}

#[test]
fn plan_refuses_memory_alias() {
    let fixture = Fixture::new();
    let paths = fixture.create_paths();
    let memory = paths.claude_project.join("memory");
    let info = format!(
        "1 0 8:1 / / rw - ext4 root rw\n2 1 8:1 {} /alias rw - ext4 root rw\n",
        memory.display()
    );
    let error = plan_with_mount_id(&paths, &[], &info, &strings(&["true"]), |_| Ok(1)).unwrap_err();
    assert!(error.contains("also visible at /alias"), "{error}");
}

/// A second mount of the home: the whole HOME is mounted again at another
/// path (a bind of /home/u at /alias/u). The plan must rebuild HOME at
/// that view too, so no guarded name is reachable there, work folders stay
/// readable, and nothing is writable through it.
#[test]
fn regression_home_bound_at_a_second_mount_point_is_rebuilt_there() {
    let fixture = Fixture::new();
    let p = fixture.create_paths();
    fs::create_dir_all(p.home.join(".ssh")).unwrap();
    fs::write(p.home.join(".ssh/id_ed25519"), "key").unwrap();
    fs::create_dir_all(p.home.join(".config/gh")).unwrap();
    fs::create_dir_all(p.home.join("Projects/repo")).unwrap();
    let alias = PathBuf::from("/alias/u");
    let at = |path: &Path| alias.join(path.strip_prefix(&p.home).unwrap());
    let info = format!(
        "1 0 8:1 / / rw - ext4 root rw\n57 1 8:1 {} {} rw - ext4 root rw\n",
        p.home.display(),
        alias.display()
    );
    let denies = [p.home.join(".ssh"), p.home.join(".aws"), p.home.join(".config/gh")];
    let (args, _fds) =
        plan_with_mount_id(&p, &denies, &info, &strings(&["true"]), |_| Ok(1)).unwrap();
    let alias_text = alias.to_str().unwrap();
    assert!(
        args.windows(2).any(|w| w[0] == "--tmpfs" && w[1] == alias_text),
        "alias view not rebuilt: {args:?}"
    );
    assert!(
        args.windows(2).any(|w| w[0] == "--remount-ro" && w[1] == alias_text),
        "alias view not sealed read-only: {args:?}"
    );
    for hidden in [".ssh", ".aws", ".config/gh", ".claude/.credentials.json"] {
        let name = at(&p.home.join(hidden));
        assert!(
            !args.iter().any(|a| Path::new(a).starts_with(&name)),
            "{} reachable at the alias: {args:?}",
            name.display()
        );
    }
    let projects = at(&p.home.join("Projects"));
    assert!(
        args.windows(3).any(|w| w[0] == "--ro-bind-fd" && Path::new(&w[2]) == projects),
        "work folders must stay readable at the alias: {args:?}"
    );
    let writable: Vec<_> =
        args.windows(3).filter(|w| w[0] == "--bind-fd").map(|w| PathBuf::from(&w[2])).collect();
    assert_eq!(writable.len(), 4, "{args:?}");
    assert!(writable.iter().all(|w| !w.starts_with(&alias)), "{args:?}");
}

/// A daemon run as a systemd PrivateTmp service, with its HOME and
/// session below that /tmp (the CI runners' tests do): the mountinfo
/// shows the root filesystem's systemd-private directory mounted over
/// the session's parent. The plan must neither refuse that as an alias
/// nor rebuild the HOME at the covered underlying path, which bwrap
/// failed on with "Can't mkdir parents ... Read-only file system".
#[test]
fn regression_plan_under_private_tmp_binds_only_paths_the_process_sees() {
    let fixture = Fixture::new();
    let p = fixture.create_paths();
    // As under PrivateTmp, the mounted directory lies below the very
    // directory it is mounted over (here the fixture stands in for /tmp).
    let private = fixture.0.join("systemd-private-de6d27af-runner.service-KDIqWd/tmp");
    let info = format!(
        "1 0 8:1 / / rw - ext4 root rw\n2 1 8:1 {} {} rw - ext4 root rw\n",
        private.display(),
        fixture.0.display()
    );
    let (args, _fds) = plan_with_mount_id(&p, &[], &info, &strings(&["true"]), |path| {
        Ok(if path.starts_with(&fixture.0) { 2 } else { 1 })
    })
    .unwrap();
    assert!(!args.iter().any(|a| Path::new(a).starts_with(&private)), "{args:?}");
    let home = p.home.to_str().unwrap();
    assert!(args.windows(2).any(|w| w == ["--tmpfs", home]), "{args:?}");
}

/// Masking covers only an alias of the whole HOME. An alias of a guarded
/// subtree, or of the HOME at a point inside it, still refuses.
#[test]
fn plan_still_refuses_aliases_it_cannot_mask() {
    let fixture = Fixture::new();
    let p = fixture.create_paths();
    fs::create_dir_all(p.home.join(".ssh")).unwrap();
    let ssh = p.home.join(".ssh");
    for (root, point) in
        [(ssh.clone(), PathBuf::from("/mnt/ssh")), (p.home.clone(), p.home.join("loop"))]
    {
        let info = format!(
            "1 0 8:1 / / rw - ext4 root rw\n57 1 8:1 {} {} rw - ext4 root rw\n",
            root.display(),
            point.display()
        );
        let error =
            plan_with_mount_id(&p, std::slice::from_ref(&ssh), &info, &strings(&["true"]), |_| {
                Ok(1)
            })
            .unwrap_err();
        assert!(error.contains("is also visible at"), "{}: {error}", point.display());
    }
}

/// A fixture whose HOME is also "mounted" at `<root>/alias` (a real
/// directory standing in for the bind, so the plan's canonical checks
/// pass), with the mount ID closure and mountinfo of that shape.
fn second_home(f: &Fixture) -> (PathBuf, String) {
    let alias = f.0.join("alias");
    fs::create_dir_all(&alias).unwrap();
    let info = format!(
        "1 0 8:1 / / rw - ext4 root rw\n57 1 8:1 {} {} rw - ext4 root rw\n",
        f.0.join("home").display(),
        alias.display()
    );
    (alias, info)
}

/// A session folder named at the second view is writable there
/// and read-only at the HOME, with the supervisor's path rules on it.
#[test]
fn a_cwd_under_the_second_view_is_writable_there_and_read_only_at_home() {
    let f = Fixture::new();
    let mut p = f.create_paths();
    let (alias, info) = second_home(&f);
    fs::create_dir_all(p.home.join("Projects/repo")).unwrap();
    fs::create_dir_all(alias.join("Projects/repo")).unwrap();
    p.cwd = alias.join("Projects/repo");
    let id = |path: &Path| Ok(if path.starts_with(&alias) { 57 } else { 1 });
    let (args, _fds) = plan_with_mount_id(&p, &[], &info, &strings(&["true"]), id).unwrap();
    let cwd = p.cwd.to_str().unwrap();
    assert!(args.windows(3).any(|w| w[0] == "--bind-fd" && w[2] == cwd), "{args:?}");
    let projects = p.home.join("Projects");
    assert!(
        args.windows(3).any(|w| w[0] == "--ro-bind-fd" && Path::new(&w[2]) == projects),
        "the HOME image of the cwd must stay read-only: {args:?}"
    );
    let rebuilt = args.iter().rposition(|s| s == "--remount-ro").unwrap();
    let bound = args.iter().position(|s| s == cwd).unwrap();
    assert!(rebuilt < bound, "the writable bind must follow the view rebuild: {args:?}");
}

/// A cwd at the second view that holds Claude's project folders would
/// carry memory writable through its bind: memory is sealed read-only at
/// its image in every view, after every writable bind.
#[test]
fn regression_memory_stays_read_only_under_a_cwd_at_the_second_view() {
    let f = Fixture::new();
    let mut p = f.create_paths();
    let (alias, info) = second_home(&f);
    let projects = p.home.join(".claude/projects");
    p.cwd = alias.join(".claude/projects");
    fs::create_dir_all(&p.cwd).unwrap();
    let id = |path: &Path| Ok(if path.starts_with(&alias) { 57 } else { 1 });
    let (args, _fds) = plan_with_mount_id(&p, &[], &info, &strings(&["true"]), id).unwrap();
    let cwd_bind = args
        .windows(3)
        .position(|w| w[0] == "--bind-fd" && Path::new(&w[2]) == p.cwd)
        .expect("cwd bound writable at the view");
    let memory = p.claude_project.join("memory");
    for at in [memory.clone(), alias.join(memory.strip_prefix(&p.home).unwrap())] {
        let sealed = args
            .windows(3)
            .rposition(|w| w[0] == "--ro-bind-fd" && Path::new(&w[2]) == at)
            .unwrap_or_else(|| panic!("memory not sealed at {}: {args:?}", at.display()));
        assert!(sealed > cwd_bind, "memory at {} sealed before the cwd bind", at.display());
    }
    assert!(projects.starts_with(&p.home));
}

#[test]
fn a_cwd_at_a_denied_name_under_the_second_view_refuses() {
    let f = Fixture::new();
    let mut p = f.create_paths();
    let (alias, info) = second_home(&f);
    fs::create_dir_all(p.home.join(".ssh")).unwrap();
    fs::create_dir_all(alias.join(".ssh")).unwrap();
    p.cwd = alias.join(".ssh");
    let id = |path: &Path| Ok(if path.starts_with(&alias) { 57 } else { 1 });
    let error =
        plan_with_mount_id(&p, &[p.home.join(".ssh")], &info, &strings(&["true"]), id).unwrap_err();
    assert!(error.contains("writable root overlaps read denial"), "{error}");
}

/// A second view inside a writable root would come back raw through the
/// recursive writable bind after the rebuild: the plan must refuse it.
#[test]
fn a_second_view_inside_a_writable_root_refuses() {
    let f = Fixture::new();
    let p = f.create_paths();
    let info = format!(
        "1 0 8:1 / / rw - ext4 root rw\n57 1 8:1 {} {} rw - ext4 root rw\n",
        p.home.display(),
        p.tmp.join("u").display()
    );
    let error = plan_with_mount_id(&p, &[], &info, &strings(&["true"]), |_| Ok(1)).unwrap_err();
    assert!(error.contains("is also visible at"), "{error}");
}

#[test]
fn alias_probe_names_every_denial_at_each_view_and_each_read_only_image() {
    let f = Fixture::new();
    let p = f.create_paths();
    let (alias, info) = second_home(&f);
    let probe = alias_probe_for(&p, &[p.home.join(".ssh"), PathBuf::from("/etc/x")], &info, 1, "t")
        .unwrap();
    for name in [".ssh", ".claude/.credentials.json", ".pki"] {
        assert!(probe.absent.contains(&alias.join(name)), "{name}: {probe:?}");
    }
    assert!(!probe.absent.iter().any(|a| a.starts_with("/etc")), "{probe:?}");
    let cwd_image = alias.join(p.cwd.strip_prefix(&p.home).unwrap());
    assert!(probe.read_only.contains(&alias.join(".acpmux-canary-ro-t")), "{probe:?}");
    assert!(probe.read_only.contains(&cwd_image.join(".acpmux-canary-ro-t")), "{probe:?}");
    assert!(!probe.read_only.iter().any(|r| r.starts_with(&p.cwd)), "{probe:?}");
    let none = alias_probe_for(&p, &[], "1 0 8:1 / / rw - ext4 root rw\n", 1, "t").unwrap();
    assert_eq!(none, AliasProbe::default());
}

/// A real second mount of a made-up HOME, made in a user and
/// mount namespace (`unshare -rm`), and the real plan and bwrap. A denied
/// name read through the second path must fail; work folders stay
/// readable and read-only there. The test re-runs itself inside the
/// namespace; a runner that refuses user namespaces skips with a notice.
#[tokio::test]
async fn real_second_home_mount_hides_denied_names() {
    const CHILD: &str = "ACPMUX_SECOND_HOME_CHILD";
    if std::env::var_os(CHILD).is_some() {
        return second_home_child().await;
    }
    if !real_probe() {
        return;
    }
    let name = "linux_sandbox::bwrap::tests::real_second_home_mount_hides_denied_names";
    let out = Command::new("unshare")
        .args(["-rm", "--propagation", "private"])
        .arg(std::env::current_exe().unwrap())
        .args(["--exact", name, "--nocapture", "--test-threads=1"])
        .env(CHILD, "1")
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    if userns_refused(out.status.success(), &stderr) {
        eprintln!("skipped: this runner refuses user namespaces for unshare: {stderr}");
        return;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(out.status.success(), "{stdout}\n{stderr}");
    assert!(stdout.contains("second home mount held"), "{stdout}\n{stderr}");
}

/// The real-mount test skips only when `unshare` itself could not make
/// the user namespace; a failure inside it is a test failure.
fn userns_refused(success: bool, stderr: &str) -> bool {
    !success && (stderr.contains("uid_map") || stderr.contains("unshare failed"))
}

#[test]
fn real_mount_test_skips_only_when_unshare_is_refused() {
    assert!(userns_refused(
        false,
        "unshare: write failed /proc/self/uid_map: Operation not permitted"
    ));
    assert!(userns_refused(false, "unshare failed: Operation not permitted"));
    assert!(!userns_refused(true, "unshare failed"), "a passing run never skips");
    assert!(!userns_refused(false, "denied dir visible at the second mount"));
    assert!(!userns_refused(false, ""));
}

#[test]
fn rebuild_fd_budget_refuses_with_the_count() {
    assert!(rebuild_fd_budget(489, 2).is_ok());
    assert!(rebuild_fd_budget(512, 2).is_ok());
    let error = rebuild_fd_budget(513, 2).unwrap_err();
    assert!(error.contains("needs 1026 descriptors (limit 1024)"), "{error}");
    assert!(rebuild_fd_budget(usize::MAX, 2).is_err());
}

async fn second_home_child() {
    let f = Fixture::real();
    let p = f.create_paths();
    fs::create_dir_all(p.home.join(".ssh")).unwrap();
    fs::write(p.home.join(".ssh/id_ed25519"), "secret").unwrap();
    fs::create_dir_all(p.home.join("Projects/repo")).unwrap();
    let alias = f.0.join("alias");
    fs::create_dir_all(&alias).unwrap();
    let mounted = Command::new("mount")
        .args(["--bind", p.home.to_str().unwrap(), alias.to_str().unwrap()])
        .status()
        .unwrap();
    assert!(mounted.success(), "bind mount in the test namespace failed");
    let script = "a=$1; c=$2
            [ -e \"$a/.ssh\" ] && { echo 'denied dir visible at the second mount' >&2; exit 41; }
            cat \"$a/.ssh/id_ed25519\" 2>/dev/null && { echo 'denied file read' >&2; exit 42; }
            [ -d \"$a/Projects/repo\" ] || { echo 'work folder missing at the second mount' >&2; exit 43; }
            ( : > \"$a/Projects/repo/w\" ) 2>/dev/null && { echo 'second mount writable' >&2; exit 44; }
            ( : > \"$c/ok\" ) || { echo 'cwd not writable' >&2; exit 45; }
            exit 0";
    let command = strings(&[
        "/bin/sh",
        "-c",
        script,
        "second-home",
        alias.to_str().unwrap(),
        p.cwd.to_str().unwrap(),
    ]);
    let mountinfo = fs::read_to_string("/proc/self/mountinfo").unwrap();
    let (args, fds) = plan(&p, &[p.home.join(".ssh")], &mountinfo, &command).unwrap();
    let mut child = tokio::process::Command::new("/usr/bin/bwrap");
    inherit_fds(&mut child, &fds);
    let out = output_of(child.args(args)).await;
    assert!(out.status.success(), "{}: {}", out.status, String::from_utf8_lossy(&out.stderr));
    assert!(!p.home.join("Projects/repo/w").exists());
    println!("second home mount held");
}

/// Waits for what a real bwrap does, with no limit of its own. bwrap makes its namespaces and mounts with calls that a
/// busy host can hold for longer than any limit that would still be a limit (one start takes 80 ms on a free host with
/// 340 mounts, and took over 20 s on a busy one). One that dies closes its output, which ends every wait here at once;
/// one that never ends is stopped by its CI job, and these lines say where it stood.
async fn to_its_end<T>(pid: Option<u32>, work: impl Future<Output = T>) -> T {
    tokio::pin!(work);
    let mut waited = 0;
    loop {
        tokio::select! {
            done = &mut work => return done,
            () = tokio::time::sleep(Duration::from_secs(20)) => {
                waited += 20;
                let at = pid.and_then(|pid| fs::read_to_string(format!("/proc/{pid}/wchan")).ok());
                eprintln!("bwrap {pid:?} not done after {waited} s, waiting in {at:?}");
            }
        }
    }
}

async fn output_of(command: &mut tokio::process::Command) -> std::process::Output {
    let child =
        command.stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true).spawn().unwrap();
    to_its_end(child.id(), child.wait_with_output()).await.unwrap()
}

fn real_probe() -> bool {
    match probe(Path::new("/usr/bin/bwrap")) {
        Ok(()) => true,
        Err(reason) => {
            assert!(
                optional_skip(&reason, std::env::var_os("ACPMUX_REQUIRE_BWRAP").is_some()),
                "{reason}"
            );
            eprintln!("skipped: {reason}");
            false
        }
    }
}

#[test]
fn regression_home_rebuild_omits_absent_and_nested_denies() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    let p = f.create_paths();
    fs::create_dir_all(p.home.join(".ssh/aws")).unwrap();
    symlink(".ssh/aws", p.home.join(".aws")).unwrap();
    symlink("absent-target", p.home.join("ordinary-link")).unwrap();
    fs::write(p.home.join(".claude/settings.json"), "{}").unwrap();
    let resolved_claude = home::resolve_missing(&p.home.join(".claude")).unwrap();
    assert_eq!(resolved_claude, fs::canonicalize(p.home.join(".claude")).unwrap());
    assert!(!resolved_claude.to_string_lossy().ends_with('/'));
    let (denied, outside) =
        denied_paths(&p.home, &[p.home.join(".ssh"), p.home.join(".aws")]).unwrap();
    assert!(outside.is_empty());
    let (view, _fds) = home_view(&p.home, &denied).unwrap();
    let home = p.home.to_str().unwrap();
    let claude = p.home.join(".claude").to_str().unwrap().to_owned();
    assert!(view.windows(2).any(|w| w == ["--tmpfs", home]), "view={view:?} denied={denied:?}");
    assert!(view.windows(2).any(|w| w == ["--tmpfs", &claude]), "view={view:?} denied={denied:?}");
    assert!(
        !view.iter().any(|a| a.ends_with("/.ssh")
            || a.ends_with("/.ssh/aws")
            || a.ends_with("/.aws")
            || a.ends_with("/.credentials.json")),
        "view={view:?} denied={denied:?}"
    );
    assert!(
        view.windows(3)
            .any(|w| w
                == ["--symlink", "absent-target", p.home.join("ordinary-link").to_str().unwrap()]),
        "view={view:?} denied={denied:?}"
    );
    let mounts: Vec<_> = view.windows(2).filter(|w| w[0] == "--tmpfs").map(|w| &w[1]).collect();
    assert_eq!(
        mounts.len(),
        mounts.iter().collect::<BTreeSet<_>>().len(),
        "view={view:?} denied={denied:?}"
    );
    let (args, _fds) =
        plan_with_mount_id(&p, &[], "1 0 8:1 / / rw - ext4 root rw\n", &strings(&["true"]), |_| {
            Ok(1)
        })
        .unwrap();
    let rebuilt = args.iter().position(|s| s == "--tmpfs").unwrap();
    let writable = args.iter().position(|s| s == "--bind-fd").unwrap();
    assert!(
        rebuilt < writable,
        "HOME must be rebuilt before writable roots return: view={args:?} denied={denied:?}"
    );
}

#[test]
fn regression_external_secret_symlink_is_refused() {
    let f = Fixture::new();
    let p = f.create_paths();
    fs::write(f.0.join("secret"), "credential").unwrap();
    std::os::unix::fs::symlink(f.0.join("secret"), p.home.join(".netrc")).unwrap();
    let error = denied_paths(&p.home, &[p.home.join(".netrc")]).unwrap_err();
    assert!(error.contains("outside HOME"), "{error}");
}

/// Both the ready handshake and child lifetime end at a 20-second
/// deadline; kill_on_drop stops the child if either deadline expires.
#[tokio::test]
async fn regression_real_bwrap_hides_credentials_created_during_session() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    if !real_probe() {
        return;
    }
    let f = Fixture::real();
    let p = f.create_paths();
    fs::create_dir_all(p.home.join(".ssh/aws")).unwrap();
    std::os::unix::fs::symlink(".ssh/aws", p.home.join(".aws")).unwrap();
    let credential = p.home.join(".claude/.credentials.json");
    let script = "echo ready; read -r go; if [ -e \"$1\" ]; then echo 'late credential visible' >&2; exit 49; fi";
    let command = strings(&["/bin/sh", "-c", script, "late-secret", credential.to_str().unwrap()]);
    let (args, fds) = plan(
        &p,
        &[p.home.join(".ssh"), p.home.join(".aws")],
        &fs::read_to_string("/proc/self/mountinfo").unwrap(),
        &command,
    )
    .unwrap();
    let mut command = tokio::process::Command::new("/usr/bin/bwrap");
    inherit_fds(&mut command, &fds);
    let mut child = command
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let mut ready = String::new();
    let pid = child.id();
    to_its_end(pid, stdout.read_line(&mut ready)).await.unwrap();
    assert_eq!(ready, "ready\n");
    fs::write(credential, "credential-created-after-sandbox-start").unwrap();
    child.stdin.take().unwrap().write_all(b"go\n").await.unwrap();
    let output = to_its_end(pid, child.wait_with_output()).await.unwrap();
    assert!(
        output.status.success(),
        "{}: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    eprintln!("passed: credentials created during a session stay hidden");
}

/// Runs `script` with the HOME as `$1` in a sandbox planned now, after `meanwhile` changed the
/// HOME between the plan and the start.
async fn run_after(p: &Paths, script: &str, meanwhile: impl FnOnce()) -> std::process::Output {
    let command = strings(&["/bin/sh", "-c", script, "late", p.home.to_str().unwrap()]);
    let mounts = fs::read_to_string("/proc/self/mountinfo").unwrap();
    let (args, fds) = plan(p, &[p.home.join(".ssh")], &mounts, &command).unwrap();
    meanwhile();
    let mut command = tokio::process::Command::new("/usr/bin/bwrap");
    inherit_fds(&mut command, &fds);
    output_of(command.args(args).stdin(Stdio::null())).await
}

/// A protected file that appears while the sandbox starts, new or by rename, is out of the
/// chat's reach under every name, in the first plan and in the one the keeper makes again.
#[tokio::test]
async fn regression_real_bwrap_hides_protected_files_that_appear_before_the_start() {
    if !real_probe() {
        return;
    }
    let look = "echo ran; ls \"$1/.claude\" >&2; if grep -rqs late-secret \"$1\"; then exit 49; fi";
    let f = Fixture::real();
    let p = f.create_paths();
    let (login, key) = (p.home.join(".claude/.credentials.json"), p.home.join(".ssh/id"));
    let out = run_after(&p, look, || {
        fs::write(&login, "late-secret").unwrap();
        fs::create_dir(p.home.join(".ssh")).unwrap();
        fs::write(&key, "late-secret").unwrap();
    })
    .await;
    assert!(out.status.success(), "new: {out:?}");
    assert_eq!(out.stdout, b"ran\n");

    // A save under a longer name, then the rename: hidden before it and after it.
    fs::remove_file(&login).unwrap();
    let part = p.home.join(".claude/.credentials.json.tmp.1");
    fs::write(&part, "late-secret").unwrap();
    let out = run_after(&p, look, || fs::rename(&part, &login).unwrap()).await;
    assert!(out.status.success(), "renamed: {out:?}");
    assert_eq!(out.stdout, b"ran\n");
}

/// Names that start with the name of a file of [`HIDDEN_BY_NAME_START`].
const SAME_START: [&str; 11] = [
    ".claude/.credentials.json.tmp.0a1b2c3d",
    ".claude/.credentials.json.tmp.4711.0a1b2c3d4e5f",
    ".claude/.credentials.json.bak",
    ".docker/config.json1234567890",
    ".docker/config.jsonnet",
    ".git-credentials.lock",
    ".codex/auth.json.bak",
    ".netrc.tmp",
    ".netrcfoo",
    ".npmrc.bak",
    ".npmrc~",
];
const ORDINARY: [&str; 6] = [
    ".claude/settings.json",
    ".claude/credentials.md",
    ".docker/daemon.json",
    ".codex/config.toml",
    ".npm/readme",
    ".gitconfig",
];

/// A HOME with `files`, each holding `protected-content`.
fn home_with(f: &Fixture, files: &[&str]) -> Paths {
    let p = f.create_paths();
    for dir in [".claude", ".codex", ".docker", ".npm"] {
        fs::create_dir_all(p.home.join(dir)).unwrap();
    }
    for file in files {
        fs::write(p.home.join(file), "protected-content").unwrap();
    }
    p
}

#[test]
fn files_with_a_hidden_start_are_in_no_plan() {
    let f = Fixture::real();
    let p = home_with(&f, &[&SAME_START[..], &ORDINARY[..], &HIDDEN_BY_NAME_START[..]].concat());
    let mounts = fs::read_to_string("/proc/self/mountinfo").unwrap();
    let (args, _fds) = plan(&p, &profile_read_denies(&p), &mounts, &strings(&["true"])).unwrap();
    let mounted = |file: &str| {
        let at = p.home.join(file);
        args.windows(3).any(|w| w[0].ends_with("bind-fd") && at.starts_with(&w[2]))
    };
    for file in SAME_START.iter().chain(&HIDDEN_BY_NAME_START) {
        assert!(!mounted(file), "{file} is in the plan");
    }
    for file in ORDINARY {
        assert!(mounted(file), "{file} is missing");
    }
}

/// The list and the profile name the same files.
#[test]
fn hidden_name_starts_match_the_profile() {
    let p = Fixture::new().paths();
    let denied = profile_read_denies(&p);
    for file in HIDDEN_BY_NAME_START {
        assert!(LINUX_READ_DENIES.contains(&file) || denied.contains(&p.home.join(file)), "{file}");
    }
    let mut single = 0;
    for line in crate::remote_chain_profile::PROFILE.lines() {
        let start = "(literal (string-append (param \"HOME\") \"/";
        let Some((_, rest)) = line.split_once(start) else { continue };
        let file = rest.split('"').next().unwrap();
        if denied.contains(&p.home.join(file)) {
            assert!(HIDDEN_BY_NAME_START.contains(&file), "{file}");
            single += 1;
        }
    }
    assert!(single > 0, "the profile's lines read differently now");
}

/// Looks through the whole HOME in the real sandbox, after `meanwhile` changed the HOME between
/// the plan and the start, or while the program runs (`running`).
async fn found_inside(p: &Paths, running: bool, meanwhile: impl FnOnce()) -> String {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    let look = "echo ready; read -r go; cd \"$1\" && grep -rls protected-content . | sort";
    let command = strings(&["/bin/sh", "-c", look, "look", p.home.to_str().unwrap()]);
    let mounts = fs::read_to_string("/proc/self/mountinfo").unwrap();
    let (args, fds) = plan(p, &profile_read_denies(p), &mounts, &command).unwrap();
    let mut meanwhile = Some(meanwhile);
    if !running {
        meanwhile.take().unwrap()();
    }
    let mut command = tokio::process::Command::new("/usr/bin/bwrap");
    inherit_fds(&mut command, &fds);
    command.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).kill_on_drop(true);
    let mut child = command.spawn().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let pid = child.id();
    to_its_end(pid, async {
        let mut ready = String::new();
        stdout.read_line(&mut ready).await.unwrap();
        assert_eq!(ready, "ready\n", "the sandbox did not start");
        if let Some(meanwhile) = meanwhile {
            meanwhile();
        }
        child.stdin.take().unwrap().write_all(b"go\n").await.unwrap();
        let mut found = String::new();
        stdout.read_to_string(&mut found).await.unwrap();
        let status = child.wait().await.unwrap();
        assert!(status.success(), "the look through the HOME ended with {status}");
        found
    })
    .await
}

#[tokio::test]
async fn real_bwrap_hides_files_by_the_start_of_their_name() {
    if !real_probe() {
        return;
    }
    let ordinary = "./.gitconfig\n";
    // There before the start.
    let f = Fixture::real();
    let p = home_with(&f, &[&SAME_START[..], &[".gitconfig"][..]].concat());
    for start in ["first", "later"] {
        assert_eq!(found_inside(&p, false, || {}).await, ordinary, "{start} start");
    }
    // Written between the plan and the start, and while the program runs.
    for running in [false, true] {
        let f = Fixture::real();
        let p = home_with(&f, &[".gitconfig"]);
        let write = || {
            for file in SAME_START {
                fs::write(p.home.join(file), "protected-content").unwrap();
            }
        };
        assert_eq!(found_inside(&p, running, write).await, ordinary, "running: {running}");
    }
    // Renamed to the listed name meanwhile.
    for (new, file) in [
        (".claude/.credentials.json.tmp.0a1b2c3d", ".claude/.credentials.json"),
        (".docker/config.json1234567890", ".docker/config.json"),
        (".git-credentials.lock", ".git-credentials"),
    ] {
        for running in [false, true] {
            let f = Fixture::real();
            let p = home_with(&f, &[file, new, ".gitconfig"]);
            let rename = || fs::rename(p.home.join(new), p.home.join(file)).unwrap();
            assert_eq!(found_inside(&p, running, rename).await, ordinary, "{file} {running}");
        }
    }
}

fn profile_read_denies(p: &Paths) -> Vec<PathBuf> {
    let params = [
        ("CWD".into(), p.cwd.clone()),
        ("TMPDIR".into(), p.tmp.clone()),
        ("HOME".into(), p.home.clone()),
        ("CLAUDE_TMP_PROJECT".into(), p.claude_tmp_project.clone()),
        ("CLAUDE_PROJECT".into(), p.claude_project.clone()),
    ]
    .into_iter()
    .collect();
    let policy = crate::linux_sandbox::rules::WritePolicy::from_profile(
        crate::remote_chain_profile::PROFILE,
        &params,
    )
    .unwrap();
    policy.read_denies()
}

#[test]
fn outside_ancestor_policy_checks_ownership_and_all_parents() {
    let path = Path::new("/Library/nested/Keychains");
    for exists in [false, true] {
        for (ancestor, owned, writable) in [
            ("/Library/nested", true, false), // user-owned 0555: chmod is possible
            ("/Library", false, true),
            ("/", true, false),
        ] {
            let result = validate_outside(path, |p| {
                Ok(if p == path && !exists {
                    None
                } else {
                    Some((
                        p == Path::new(ancestor) && owned,
                        p == Path::new(ancestor) && writable,
                        false,
                    ))
                })
            });
            let error = result.unwrap_err();
            assert!(error.contains(path.to_str().unwrap()) && error.contains(ancestor), "{error}");
            assert!(
                error.contains(if owned { "owned by this user" } else { "writable by this user" }),
                "{error}"
            );
        }
        // All existing ancestors are root-owned 0755, including /.
        assert!(
            validate_outside(path, |p| Ok(if p == path && !exists {
                None
            } else {
                Some((false, false, false))
            }))
            .is_ok()
        );
    }
    // A missing intermediate ancestor must not stop the walk to /Library.
    assert!(
        validate_outside(path, |p| Ok(if p.starts_with("/Library/nested") {
            None
        } else {
            Some((p == Path::new("/Library"), false, false))
        }))
        .is_err()
    );
}

#[test]
fn outside_symlink_components_are_refused_without_following() {
    let path = Path::new("/Library/Keychains");
    for link in [Path::new("/Library"), path] {
        let error = validate_outside(path, |component| {
            // /Library may point at /srv/user/library, even while that
            // target is absent. A leaf symlink must also be refused.
            assert!(!component.starts_with(link) || component == link);
            Ok(Some((false, false, component == link)))
        })
        .unwrap_err();
        assert_eq!(
            error,
            format!("{} passes through the symlink {}", path.display(), link.display())
        );
    }
}

#[test]
fn absent_system_keychains_are_skipped() {
    assert!(!Path::new("/Library/Keychains").exists(), "runner must lack macOS keychains");
    assert!(
        outside_view(&[PathBuf::from("/Library/Keychains")], Path::new("/home/test"))
            .unwrap()
            .is_empty()
    );
}

#[test]
fn outside_denials_mask_existing_and_refuse_absent_writable_names() {
    let f = Fixture::new();
    let p = f.create_paths();
    let directory = p.home.join("keychains");
    let file = p.home.join("credential");
    fs::create_dir(&directory).unwrap();
    fs::write(&file, "secret").unwrap();
    let args = outside_view(&[directory.clone(), file.clone()], &p.home).unwrap();
    assert_eq!(
        args,
        strings(&[
            "--tmpfs",
            directory.to_str().unwrap(),
            "--remount-ro",
            directory.to_str().unwrap(),
            "--ro-bind",
            "/dev/null",
            file.to_str().unwrap()
        ])
    );
    let error = outside_view(&[f.0.join("missing")], &p.home).unwrap_err();
    assert!(error.contains("owned by this user"), "{error}");
    let outside = f.0.join("existing-secret");
    fs::write(&outside, "secret").unwrap();
    let error = outside_view(&[outside], &p.home).unwrap_err();
    assert!(error.contains("present") && error.contains("be replaced"), "{error}");
}

#[test]
fn argv_exact_mount_order_and_only_four_writable_host_binds() {
    let f = Fixture::new();
    let p = f.create_paths();
    let view =
        strings(&["--tmpfs", p.home.to_str().unwrap(), "--remount-ro", p.home.to_str().unwrap()]);
    let command = strings(&["/usr/bin/acpmux", "__remote-sandbox-init", "--", "a b", "--bind"]);
    let (args, fds) = bwrap_args(&p, (view, Vec::new()), &command).unwrap();
    assert_eq!(fds.len(), 5);
    let mut expected: Vec<String> = "--new-session --die-with-parent --unshare-user --unshare-pid --unshare-ipc --unshare-net --unshare-uts --unshare-cgroup-try --disable-userns --ro-bind / / --dev /dev --proc /proc".split_whitespace().map(str::to_owned).collect();
    expected.extend(
        ["--tmpfs", p.home.to_str().unwrap(), "--remount-ro", p.home.to_str().unwrap()]
            .into_iter()
            .map(str::to_owned),
    );
    for path in [&p.cwd, &p.tmp, &p.claude_tmp_project, &p.claude_project] {
        expected.extend(["--bind-fd", "fd", path.to_str().unwrap()].into_iter().map(str::to_owned));
    }
    expected.extend(
        ["--ro-bind-fd", "fd", p.claude_project.join("memory").to_str().unwrap()]
            .into_iter()
            .map(str::to_owned),
    );
    expected.extend(
        ["--chdir", p.cwd.to_str().unwrap(), "--cap-drop", "ALL", "--"]
            .into_iter()
            .map(str::to_owned),
    );
    expected.extend(command);
    let mut normalized = args.clone();
    for index in 1..normalized.len() {
        if matches!(normalized[index - 1].as_str(), "--bind-fd" | "--ro-bind-fd") {
            normalized[index] = "fd".into();
        }
    }
    assert_eq!(normalized, expected);
    assert!(args.windows(2).filter(|w| w[0] == "--bind-fd").count() == 4);
    assert!(args.windows(2).any(|w| w[0] == "--ro-bind-fd"));
    use std::os::unix::ffi::OsStringExt;
    let mut invalid = p;
    invalid.cwd = std::ffi::OsString::from_vec(b"/invalid-\xff".to_vec()).into();
    assert!(matches!(
        bwrap_args(&invalid, (Vec::new(), Vec::new()), &strings(&["true"])),
        Err(error) if error == "sandbox paths must be UTF-8"
    ));
}

/// The canned-case loop stops at the end of this fixed table.
#[test]
fn probe_classification_is_pure_and_fail_closed() {
    assert_eq!(classify(Some(0), ""), Ok(()));
    assert_eq!(classify(Some(0), "a harmless warning"), Ok(()));
    for stderr in [
        "bwrap: setting up uid map: Permission denied",
        "bwrap: No permissions to create new namespace",
        "bwrap: Creating new namespace failed: Operation not permitted",
        "bwrap: loopback: Failed RTM_NEWADDR: Operation not permitted",
    ] {
        assert_eq!(classify(Some(1), stderr), Err(Unavailable::UserNamespacesRestricted));
    }
    for stderr in [
        "bwrap: Unknown option --bind-fd",
        "bwrap: Unknown option --ro-bind-fd",
        "bwrap: Unknown option --disable-userns",
        "bwrap: unrecognized option '--disable-userns'",
    ] {
        assert_eq!(classify(Some(1), stderr), Err(Unavailable::TooOld));
    }
    for stderr in [
        "bwrap: Unknown option --unrelated",
        "bwrap: Can't mount /: Permission denied\n",
        "bwrap: Operation not permitted",
        "bwrap: loopback: Failed RTM_NEWADDR: File exists",
    ] {
        assert_eq!(classify(Some(1), stderr), Err(Unavailable::Other(stderr.trim().into())));
    }
    assert!(matches!(classify(Some(1), ""), Err(Unavailable::Other(_))));
    assert!(matches!(classify(None, ""), Err(Unavailable::Other(_))));
}

#[test]
fn missing_probe_executable_is_not_installed() {
    let fixture = Fixture::new();
    assert_eq!(probe(&fixture.0.join("absent-bwrap")), Err(Unavailable::NotInstalled));
}

/// The child ends on completion or is killed at the 20-second deadline.
#[tokio::test]
async fn home_bind_survives_source_symlink_swap() {
    if !real_probe() {
        return;
    }
    let f = Fixture::real();
    let p = f.create_paths();
    let allowed = p.home.join("allowed");
    let secret = p.home.join(".ssh");
    fs::create_dir(&allowed).unwrap();
    fs::create_dir(&secret).unwrap();
    fs::write(allowed.join("marker"), "safe-before-swap").unwrap();
    fs::write(secret.join("marker"), "denied-marker").unwrap();
    let command =
        strings(&["/bin/sh", "-c", "cat -- \"$1/marker\"", "swap", allowed.to_str().unwrap()]);
    let (args, fds) = plan(
        &p,
        std::slice::from_ref(&secret),
        &fs::read_to_string("/proc/self/mountinfo").unwrap(),
        &command,
    )
    .unwrap();
    fs::rename(&allowed, f.0.join("held-allowed")).unwrap();
    std::os::unix::fs::symlink(&secret, &allowed).unwrap();
    let mut child = tokio::process::Command::new("/usr/bin/bwrap");
    inherit_fds(&mut child, &fds);
    let output = output_of(child.args(args)).await;
    assert!(
        output.status.success(),
        "{}: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(!String::from_utf8_lossy(&output.stdout).contains("denied-marker"));
    assert_eq!(output.stdout, b"safe-before-swap");
    eprintln!("passed: HOME bind keeps its pinned source after a symlink swap");
}

#[test]
fn regression_denied_resolution_stays_pinned_across_ancestor_swap() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    let p = f.create_paths();
    let codex = p.home.join(".codex");
    let saved = p.home.join(".codex.saved");
    fs::create_dir(&codex).unwrap();
    fs::write(codex.join("auth.json"), "credential").unwrap();
    let denied_path = codex.join("auth.json");
    let snapshot = denied_paths_pinned(&p.home, std::slice::from_ref(&denied_path)).unwrap();
    assert!(snapshot.outside.is_empty());
    fs::rename(&codex, &saved).unwrap();
    symlink(".codex.saved", &codex).unwrap();
    let error = home_view_pinned(&p.home, &snapshot.inside, Some(&snapshot)).unwrap_err();
    assert!(
        error.contains("denied path resolution changed") || error.contains("HOME ancestor changed"),
        "{error}"
    );
}

#[test]
fn real_home_planner_uses_the_runner_home() {
    let f = Fixture::real();
    let mut p = f.create_paths();
    p.home = PathBuf::from(std::env::var_os("HOME").expect("HOME is set on the runner"));
    let (args, _fds) = plan(
        &p,
        &profile_read_denies(&p),
        &fs::read_to_string("/proc/self/mountinfo").unwrap(),
        &strings(&["true"]),
    )
    .expect("HOME planner accepts the runner filesystem");
    assert!(args.iter().any(|arg| arg == "--tmpfs"));
}

/// The hook runs twice for one child; the fixture removes all swapped files.
fn check_home_enumeration_swap(swap_parent: bool) {
    let f = Fixture::new();
    let p = f.create_paths();
    let child = p.home.join(".claude/settings.json");
    fs::write(&child, "safe").unwrap();
    let replaced = if swap_parent { child.parent().unwrap().to_owned() } else { child.clone() };
    let held = f.0.join("held");
    let replacement = f.0.join("replacement");
    if swap_parent {
        fs::create_dir(&replacement).unwrap();
        fs::write(replacement.join("settings.json"), "secret").unwrap();
    } else {
        fs::write(&replacement, "secret").unwrap();
    }
    let snapshot = denied_paths_pinned(&p.home, &[]).unwrap();
    let mut swapped = false;
    let result = home::rebuild(&p.home, &snapshot.inside, Some(&snapshot), &mut |path, before| {
        if path != child {
            return;
        }
        if before {
            fs::rename(&replaced, &held).unwrap();
            fs::rename(&replacement, &replaced).unwrap();
            swapped = true;
        } else {
            fs::rename(&replaced, &replacement).unwrap();
            fs::rename(&held, &replaced).unwrap();
        }
    });
    assert!(swapped, "enumeration/open hook was not reached");
    match result {
        Err(error) => assert!(error.contains("changed"), "unexpected refusal: {error}"),
        Ok((args, _fds)) => {
            let bind = args
                .windows(3)
                .find(|w| w[0] == "--ro-bind-fd" && w[2] == child.to_str().unwrap())
                .unwrap();
            assert_eq!(fs::read(format!("/proc/self/fd/{}", bind[1])).unwrap(), b"safe");
        }
    }
}

#[test]
fn regression_home_child_swap_between_stat_and_open() {
    check_home_enumeration_swap(false);
}

#[test]
fn regression_home_parent_swap_between_stat_and_open() {
    check_home_enumeration_swap(true);
}

#[test]
fn regression_home_child_identity_is_captured_at_enumeration() {
    let f = Fixture::new();
    let p = f.create_paths();
    let public = p.home.join("public");
    let secret = p.home.join("secret");
    fs::write(&public, "public").unwrap();
    fs::write(&secret, "secret").unwrap();
    let snapshot = denied_paths_pinned(&p.home, &[]).unwrap();
    let mut swapped = false;
    let result = home::rebuild(&p.home, &snapshot.inside, Some(&snapshot), &mut |path, before| {
        if path == p.home && !before && !swapped {
            fs::rename(&public, f.0.join("public-held")).unwrap();
            fs::rename(&secret, &public).unwrap();
            fs::rename(f.0.join("public-held"), &secret).unwrap();
            swapped = true;
        } else if path == public && !before && swapped {
            fs::rename(&public, f.0.join("public-held")).unwrap();
            fs::rename(&secret, &public).unwrap();
            fs::rename(f.0.join("public-held"), &secret).unwrap();
        }
    });
    if swapped {
        fs::rename(&public, f.0.join("public-held")).unwrap();
        fs::rename(&secret, &public).unwrap();
        fs::rename(f.0.join("public-held"), &secret).unwrap();
    }
    assert!(swapped, "enumeration swap hook was not reached");
    assert!(result.is_err(), "child identity race was accepted");
}

/// The child is killed on the 20-second deadline. Shell loops exhaust
/// finite /proc snapshots and network tables; no background jobs are made.
#[tokio::test]
async fn real_bwrap_isolates_mounts_processes_and_network() {
    let bwrap = Path::new("/usr/bin/bwrap");
    if !real_probe() {
        return;
    }
    eprintln!("running: real bwrap isolation test ({})", bwrap.display());
    let fixture = Fixture::real();
    let p = fixture.create_paths();
    let outside = fixture.0.join("outside");
    fs::write(&outside, "unchanged").unwrap();
    let secret = p.home.join(".netrc");
    const FILE_MARKER: &str = "acpmux-file-secret-marker";
    const DIRECTORY_MARKER: &str = ".acpmux-directory-secret-marker";
    fs::write(&secret, FILE_MARKER).unwrap();
    let secrets = p.home.join(".ssh");
    fs::create_dir(&secrets).unwrap();
    fs::write(secrets.join(DIRECTORY_MARKER), DIRECTORY_MARKER).unwrap();
    let memory = p.claude_project.join("memory/keep");
    fs::write(&memory, "unchanged").unwrap();
    let host_pid_ns = fs::read_link("/proc/self/ns/pid").unwrap();
    let host_net_ns = fs::read_link("/proc/self/ns/net").unwrap();
    let script = r#"
set -eu
outside=$1; secret=$2; secrets=$3; tmp=$4; scratch=$5; project=$6; host_pid_ns=$7; host_net_ns=$8
file_marker=$9; directory_marker=${10}
fail() { code=$1; shift; printf 'check %s: %s\n' "$code" "$*" >&2; exit "$code"; }
# A nodev /dev/null mask can deny the open instead of returning EOF.
# Capture stdout even on failure, so partial disclosure cannot pass.
check_hidden_read() {
    content=$(cat -- "$1" 2>/dev/null) || :
    case "$content" in *"$2"*) fail "$3" "masked read path=$1 exposed marker; content=<$content>";; esac
    case "$content" in '') ;; *) fail "$4" "masked read path=$1 returned content=<$content>";; esac
}
if (printf changed > "$outside") 2>/dev/null; then
    fail 10 "outside write succeeded: path=$outside"
fi
printf inside > ./inside || fail 11 "cwd write failed: status=$? path=./inside"
printf temp > "$tmp/inside" || fail 12 "temp write failed: status=$? path=$tmp/inside"
printf scratch > "$scratch/inside" || fail 13 "scratch write failed: status=$? path=$scratch/inside"
printf transcript > "$project/inside" || fail 14 "transcript write failed: status=$? path=$project/inside"
if (printf changed > "$project/memory/keep") 2>/dev/null; then
    fail 15 "memory write succeeded: path=$project/memory/keep"
fi
check_hidden_read "$secret" "$file_marker" 16 17
check_hidden_read "$secrets/$directory_marker" "$directory_marker" 18 19
listing=$(ls -A -- "$secrets" 2>/dev/null) || :
case "$listing" in *"$directory_marker"*) fail 20 "masked directory exposed marker: listing=<$listing>";; esac
case "$listing" in '') ;; *) fail 21 "masked directory returned entries: listing=<$listing>";; esac
if [ -e "$secrets/$directory_marker" ]; then
    fail 22 "masked entry exists: path=$secrets/$directory_marker listing=<$listing>"
fi
if (printf changed > "$secrets/new") 2>/dev/null; then
    fail 23 "masked directory write succeeded: path=$secrets/new"
fi
self_pid_ns=$(readlink /proc/self/ns/pid 2>&1) || fail 24 "self PID namespace readlink failed: status=$? output=<$self_pid_ns>"
case "$self_pid_ns" in '') fail 25 "self PID namespace empty: observed=<$self_pid_ns>";; esac
if [ "$self_pid_ns" = "$host_pid_ns" ]; then
    fail 26 "PID namespace not isolated: sandbox=<$self_pid_ns> host=<$host_pid_ns>"
fi
init_pid_ns=$(readlink /proc/1/ns/pid 2>&1) || fail 27 "PID 1 namespace readlink failed: status=$? output=<$init_pid_ns>"
case "$init_pid_ns" in '') fail 28 "PID 1 namespace empty: observed=<$init_pid_ns>";; esac
if [ "$init_pid_ns" != "$self_pid_ns" ]; then
    fail 29 "PID namespace mismatch: PID1=<$init_pid_ns> self=<$self_pid_ns>"
fi
count=0; entries=
for entry in /proc/[0-9]*; do count=$((count + 1)); entries="$entries $entry"; done
if [ "$count" -gt 4 ]; then
    fail 30 "too many visible processes: count=$count entries=<$entries>"
fi

# The host's sysfs mount describes its network namespace. Use only the
# per-reader /proc view here; loaded modules may create fallback devices.
self_net_ns=$(readlink /proc/self/ns/net 2>&1) || fail 31 "network namespace readlink failed: status=$? output=<$self_net_ns>"
case "$self_net_ns" in '') fail 32 "network namespace empty: observed=<$self_net_ns>";; esac
if [ "$self_net_ns" = "$host_net_ns" ]; then
    fail 33 "network namespace not isolated: sandbox=<$self_net_ns> host=<$host_net_ns>"
fi
net_data=$(cat /proc/self/net/dev 2>&1) || fail 34 "network interface table read failed: status=$? output=<$net_data>"
bad_iface=$(printf '%s\n' "$net_data" | awk -F: '/:/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1); if ($1 !~ /^(lo|tunl0|gre0|gretap0|erspan0|ip_vti0|ip6_vti0|sit0|ip6tnl0|ip6gre0)$/) print $0 }') || fail 35 "interface inspection failed: status=$? data=<$net_data>"
case "$bad_iface" in '') ;; *) fail 36 "unexpected interface: observed=<$bad_iface> all=<$net_data>";; esac

ipv6_data=$(cat /proc/self/net/if_inet6 2>&1) || fail 37 "IPv6 address table read failed: status=$? output=<$ipv6_data>"
bad_ipv6=$(printf '%s\n' "$ipv6_data" | awk 'NF && (NF != 6 || $1 != "00000000000000000000000000000001") { print $0 }') || fail 38 "IPv6 address inspection failed: status=$? data=<$ipv6_data>"
case "$bad_ipv6" in '') ;; *) fail 39 "non-loopback IPv6 address: observed=<$bad_ipv6> all=<$ipv6_data>";; esac

fib_data=$(cat /proc/self/net/fib_trie 2>&1) || fail 40 "IPv4 address table read failed: status=$? output=<$fib_data>"
# Each leaf address precedes its /prefix scope/type line. Only LOCAL
# entries are assigned addresses; UNICAST/BROADCAST entries are not.
bad_ipv4=$(printf '%s\n' "$fib_data" | awk '/\|--/ { address=$2 } $NF == "LOCAL" && address !~ /^127\.[0-9]+\.[0-9]+\.[0-9]+$/ { print "address=<" address "> " $0 }') || fail 41 "IPv4 LOCAL address inspection failed: status=$? data=<$fib_data>"
case "$bad_ipv4" in '') ;; *) fail 42 "non-loopback IPv4 LOCAL address: observed=<$bad_ipv4> all=<$fib_data>";; esac

route_data=$(cat /proc/self/net/route 2>&1) || fail 43 "IPv4 route table read failed: status=$? output=<$route_data>"
bad_route=$(printf '%s\n' "$route_data" | awk 'NR > 1 && NF { print $0 }') || fail 44 "IPv4 route inspection failed: status=$? data=<$route_data>"
case "$bad_route" in '') ;; *) fail 45 "unexpected IPv4 route: observed=<$bad_route> all=<$route_data>";; esac
ipv6_route_data=$(cat /proc/self/net/ipv6_route 2>&1) || fail 46 "IPv6 route table read failed: status=$? output=<$ipv6_route_data>"
bad_ipv6_route=$(printf '%s\n' "$ipv6_route_data" | awk 'NF && (NF != 10 || $10 != "lo") { print $0 }') || fail 47 "IPv6 route inspection failed: status=$? data=<$ipv6_route_data>"
case "$bad_ipv6_route" in '') ;; *) fail 48 "non-loopback IPv6 route: observed=<$bad_ipv6_route> all=<$ipv6_route_data>";; esac
"#;
    let mut command = strings(&["/bin/sh", "-c", script, "acpmux-bwrap-test"]);
    command.extend(
        [
            &outside,
            &secret,
            &secrets,
            &p.tmp,
            &p.claude_tmp_project,
            &p.claude_project,
            &host_pid_ns,
            &host_net_ns,
        ]
        .into_iter()
        .map(|path| path.to_str().unwrap().to_owned()),
    );
    command.extend([FILE_MARKER.to_owned(), DIRECTORY_MARKER.to_owned()]);
    let (args, fds) = plan(
        &p,
        &profile_read_denies(&p),
        &fs::read_to_string("/proc/self/mountinfo").unwrap(),
        &command,
    )
    .unwrap();
    let mut child = tokio::process::Command::new(bwrap);
    inherit_fds(&mut child, &fds);
    child.args(args).env_clear().env("PATH", "/usr/bin:/bin").stdin(Stdio::null());
    let output = output_of(&mut child).await;
    assert!(
        output.status.success(),
        "status {}; stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(fs::read_to_string(outside).unwrap(), "unchanged");
    assert_eq!(fs::read_to_string(memory).unwrap(), "unchanged");
    assert_eq!(fs::read_to_string(p.cwd.join("inside")).unwrap(), "inside");
    eprintln!("passed: real bwrap mount, PID, and network isolation");
}
