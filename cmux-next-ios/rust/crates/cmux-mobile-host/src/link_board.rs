//! The Mac's view of each connected phone's link, for a person asking "which path is my phone
//! on?": `cmux-mobile-host links` reads it. While a link is up, its report
//! (`cmux_mobile_link::link_report`: path as a person names it, candidate types, round trip,
//! throughput) is written with the others to `<state dir>/links.json` (0600, replaced atomically)
//! every [`WRITE_EVERY`], and once more when a link closes. The host pings each link every
//! [`PING_EVERY`] so the Mac side has a round trip of its own.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use cmux_mobile_link::link_report::{LinkReport, RouteWatch};
use cmux_mobile_link::{Link, LinkPath, TransportKind};
use serde::{Deserialize, Serialize};
use tokio::sync::watch;

/// The file beside the host's log.
pub const FILE: &str = "links.json";
pub const WRITE_EVERY: Duration = Duration::from_secs(2);
pub const PING_EVERY: Duration = Duration::from_secs(5);

/// One phone's line, as written.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub session_id: String,
    pub phone: String,
    /// Unix seconds the link came up.
    pub since: u64,
    pub transport: String,
    pub path: String,
    pub local_candidate: Option<String>,
    pub remote_candidate: Option<String>,
    pub rtt_ms: Option<u32>,
    pub rtt_p50_ms: Option<u32>,
    pub send_bps: u64,
    pub receive_bps: u64,
    pub bytes_sent: u64,
    pub bytes_received: u64,
}

/// The file's shape.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Board {
    /// Unix seconds the file was written.
    pub written_at: u64,
    pub links: Vec<Entry>,
}

impl Entry {
    pub fn of(session_id: &str, phone: &str, since: u64, report: &LinkReport) -> Self {
        Self {
            session_id: session_id.to_owned(),
            phone: phone.to_owned(),
            since,
            transport: report.transport.to_owned(),
            path: report.path.as_str().to_owned(),
            local_candidate: report.candidates.local.map(|kind| kind.as_str().to_owned()),
            remote_candidate: report.candidates.remote.map(|kind| kind.as_str().to_owned()),
            rtt_ms: report.rtt_ms,
            rtt_p50_ms: report.rtt_p50_ms,
            send_bps: report.send_bps,
            receive_bps: report.receive_bps,
            bytes_sent: report.bytes_sent,
            bytes_received: report.bytes_received,
        }
    }
}

struct Live {
    phone: String,
    since: u64,
    link: Link,
    transport: TransportKind,
    path: watch::Receiver<LinkPath>,
    peer: cmux_mobile_link::dial::PeerAddr,
    route: RouteWatch,
}

impl Live {
    fn entry(&self, session_id: &str) -> Entry {
        let report =
            self.link.report(self.transport, *self.path.borrow(), *self.peer.borrow(), *self.route.borrow());
        Entry::of(session_id, &self.phone, self.since, &report)
    }
}

#[derive(Default)]
struct Registry {
    live: BTreeMap<String, Live>,
    dir: Option<PathBuf>,
    writer: bool,
}

fn registry() -> &'static Mutex<Registry> {
    static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();
    REGISTRY.get_or_init(Mutex::default)
}

fn lock() -> std::sync::MutexGuard<'static, Registry> {
    registry().lock().unwrap_or_else(PoisonError::into_inner)
}

fn unix_now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_secs())
}

/// Removes its link from the board when dropped (the link's task ended).
pub struct Registration {
    session_id: String,
}

impl Drop for Registration {
    fn drop(&mut self) {
        let dir = {
            let mut registry = lock();
            registry.live.remove(&self.session_id);
            registry.dir.clone()
        };
        if let Some(dir) = dir {
            let _ = write(&dir);
        }
    }
}

/// Puts a link that just came up on the board written to `dir`, and starts the writer and
/// pinger the first time.
pub fn register(
    dir: &Path,
    session_id: &str,
    phone: &str,
    connected: &cmux_mobile_link::Connected,
) -> Registration {
    let start = {
        let mut registry = lock();
        registry.dir = Some(dir.to_owned());
        registry.live.insert(
            session_id.to_owned(),
            Live {
                phone: phone.to_owned(),
                since: unix_now(),
                link: connected.link.clone(),
                transport: connected.transport,
                path: connected.path.clone(),
                peer: connected.peer.clone(),
                route: connected.route.clone(),
            },
        );
        !std::mem::replace(&mut registry.writer, true)
    };
    if start {
        tokio::spawn(run());
    }
    let _ = write(dir);
    Registration { session_id: session_id.to_owned() }
}

/// The board as it stands.
pub fn snapshot() -> Board {
    let registry = lock();
    Board {
        written_at: unix_now(),
        links: registry.live.iter().map(|(session, live)| live.entry(session)).collect(),
    }
}

fn write(dir: &Path) -> std::io::Result<()> {
    let board = snapshot();
    write_board(dir, &board)
}

/// Writes `board` to `<dir>/links.json` (0600) through a temporary file.
pub fn write_board(dir: &Path, board: &Board) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    let json = serde_json::to_vec_pretty(board).map_err(std::io::Error::other)?;
    let temporary = dir.join(format!(".{FILE}.{}", std::process::id()));
    {
        use std::io::Write;
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary)?;
        file.write_all(&json)?;
    }
    std::fs::rename(&temporary, dir.join(FILE))
}

async fn run() {
    let mut write_tick = tokio::time::interval(WRITE_EVERY);
    let mut ping_tick = tokio::time::interval(PING_EVERY);
    loop {
        tokio::select! {
            _ = write_tick.tick() => {
                let dir = lock().dir.clone();
                if let Some(dir) = dir
                    && let Err(error) = write(&dir)
                {
                    tracing::debug!(%error, "could not write links.json");
                }
            }
            _ = ping_tick.tick() => {
                let links: Vec<Link> = lock().live.values().map(|live| live.link.clone()).collect();
                for link in links {
                    tokio::spawn(async move {
                        let _ = tokio::time::timeout(PING_EVERY, link.ping()).await;
                    });
                }
            }
        }
    }
}

/// Reads `<dir>/links.json`.
pub fn read(dir: &Path) -> std::io::Result<Board> {
    let bytes = std::fs::read(dir.join(FILE))?;
    serde_json::from_slice(&bytes).map_err(std::io::Error::other)
}

fn rate(bytes_per_second: u64) -> String {
    match bytes_per_second {
        0..=999 => format!("{bytes_per_second} B/s"),
        1_000..=999_999 => format!("{:.1} kB/s", bytes_per_second as f64 / 1e3),
        _ => format!("{:.1} MB/s", bytes_per_second as f64 / 1e6),
    }
}

fn ago(now: u64, since: u64) -> String {
    let secs = now.saturating_sub(since);
    match secs {
        0..=59 => format!("{secs}s"),
        60..=3599 => format!("{}m", secs / 60),
        _ => format!("{}h{}m", secs / 3600, (secs % 3600) / 60),
    }
}

/// The table `cmux-mobile-host links` prints. A board older than `stale_after` (the host is not
/// running, or crashed) says so instead of listing links that may be gone.
pub fn render(board: &Board, now: u64, stale_after: Duration) -> String {
    use std::fmt::Write;
    if now.saturating_sub(board.written_at) > stale_after.as_secs() {
        return format!(
            "no current report: links.json was last written {} ago (is the Mac's iPhone host running?)\n",
            ago(now, board.written_at)
        );
    }
    if board.links.is_empty() {
        return "no phone is connected\n".into();
    }
    let header = ["PHONE", "TRANSPORT", "PATH", "CANDIDATES", "RTT", "IN", "OUT", "UP"];
    let rows: Vec<[String; 8]> = board
        .links
        .iter()
        .map(|entry| {
            let candidates = match (&entry.local_candidate, &entry.remote_candidate) {
                (None, None) => "-".to_owned(),
                (local, remote) => {
                    format!("{} -> {}", local.as_deref().unwrap_or("?"), remote.as_deref().unwrap_or("?"))
                }
            };
            let rtt = match (entry.rtt_ms, entry.rtt_p50_ms) {
                (Some(last), Some(p50)) if last != p50 => format!("{last} ms (p50 {p50})"),
                (Some(last), _) => format!("{last} ms"),
                _ => "-".into(),
            };
            [
                entry.phone.chars().take(8).collect(),
                entry.transport.clone(),
                entry.path.clone(),
                candidates,
                rtt,
                rate(entry.receive_bps),
                rate(entry.send_bps),
                ago(now, entry.since),
            ]
        })
        .collect();
    let mut widths = header.map(str::len);
    for row in &rows {
        for (width, cell) in widths.iter_mut().zip(row) {
            *width = (*width).max(cell.chars().count());
        }
    }
    let mut out = String::new();
    let mut line = |cells: Vec<&str>| {
        let text: Vec<String> =
            cells.iter().zip(widths).map(|(cell, width)| format!("{cell:<width$}")).collect();
        let _ = writeln!(out, "{}", text.join("  ").trim_end());
    };
    line(header.to_vec());
    for row in &rows {
        line(row.iter().map(String::as_str).collect());
    }
    out
}

/// Every host state directory with a `links.json` under `root` (`~/Library/Application Support`):
/// `<app>/cmux-mobile-host` and a tagged build's `<app>/<backend>/cmux-mobile-host`, so a person
/// who runs `links` by hand finds NIGHTLY's and each dev build's board without knowing the path.
pub fn find_boards(root: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let Ok(apps) = std::fs::read_dir(root) else { return found };
    for app in apps.flatten() {
        let app = app.path();
        let direct = app.join("cmux-mobile-host");
        if direct.join(FILE).is_file() {
            found.push(direct);
        }
        if let Ok(nested) = std::fs::read_dir(&app) {
            for inner in nested.flatten() {
                let dir = inner.path().join("cmux-mobile-host");
                if dir.join(FILE).is_file() {
                    found.push(dir);
                }
            }
        }
    }
    found.sort();
    found
}

/// The app a state directory belongs to (`com.cmuxterm.app.nightly`), for a heading.
fn owner(dir: &Path, root: &Path) -> String {
    dir.strip_prefix(root)
        .ok()
        .and_then(|rest| rest.components().next())
        .map_or_else(|| dir.display().to_string(), |first| first.as_os_str().to_string_lossy().into_owned())
}

/// `cmux-mobile-host links [--state-dir DIR] [--all] [--json]`. With no directory (and no
/// `CMUX_MOBILE_STATE_DIR`, passed as `env_dir`), every fresh board under `search_root`, each under
/// its app's name; `--all` keeps stale ones too.
pub fn cli(args: &[String], env_dir: Option<PathBuf>, search_root: &Path) -> anyhow::Result<String> {
    let mut dir = env_dir;
    let mut json = false;
    let mut all = false;
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--json" => json = true,
            "--all" => all = true,
            "--state-dir" => {
                dir = Some(PathBuf::from(
                    args.next().ok_or_else(|| anyhow::anyhow!("--state-dir needs a directory"))?,
                ));
            }
            other => {
                anyhow::bail!("unknown argument {other} (usage: links [--state-dir DIR] [--all] [--json])")
            }
        }
    }
    let now = unix_now();
    let stale = WRITE_EVERY * 5;
    if let Some(dir) = dir {
        let board = match read(&dir) {
            Ok(board) => board,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Ok(format!(
                    "no links.json in {} (no phone has connected to this host yet)\n",
                    dir.display()
                ));
            }
            Err(error) => anyhow::bail!("reading {}: {error}", dir.join(FILE).display()),
        };
        if json {
            return Ok(format!("{}\n", serde_json::to_string_pretty(&board)?));
        }
        return Ok(render(&board, now, stale));
    }
    let mut boards = Vec::new();
    for dir in find_boards(search_root) {
        if let Ok(board) = read(&dir)
            && (all || now.saturating_sub(board.written_at) <= stale.as_secs())
        {
            boards.push((owner(&dir, search_root), board));
        }
    }
    if json {
        let map: BTreeMap<String, Board> = boards.into_iter().collect();
        return Ok(format!("{}\n", serde_json::to_string_pretty(&map)?));
    }
    if boards.is_empty() {
        return Ok(format!(
            "no running iPhone host has a current links.json under {} (--all lists stale ones)\n",
            search_root.display()
        ));
    }
    let mut out = String::new();
    for (app, board) in boards {
        out.push_str(&format!("{app}:\n"));
        out.push_str(&render(&board, now, if all { Duration::MAX } else { stale }));
        out.push('\n');
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_mobile_link::link_report::{CandidateKind, CandidatePair, PathLabel};

    fn report(path: PathLabel, local: Option<CandidateKind>, remote: Option<CandidateKind>) -> LinkReport {
        LinkReport {
            transport: "wireguard",
            path,
            candidates: CandidatePair { local, remote },
            rtt_ms: Some(4),
            rtt_p50_ms: Some(3),
            bytes_sent: 1_000,
            bytes_received: 90_000,
            send_bps: 120,
            receive_bps: 45_300,
            echo_ms: None,
            echo_p50_ms: None,
            echo_samples: 0,
        }
    }

    #[test]
    fn the_table_names_each_phones_path_candidates_and_rtt() {
        let board = Board {
            written_at: 1_000,
            links: vec![
                Entry::of(
                    "s1",
                    "b553a6e0-3db5-4654-8d51-a8912e1c49ad",
                    880,
                    &report(PathLabel::DirectLan, Some(CandidateKind::Host), Some(CandidateKind::Host)),
                ),
                Entry::of(
                    "s2",
                    "ddede0e9-6f5c",
                    999,
                    &report(PathLabel::Turn, Some(CandidateKind::Relay), None),
                ),
            ],
        };
        let table = render(&board, 1_001, Duration::from_secs(10));
        let lines: Vec<&str> = table.lines().collect();
        assert_eq!(lines.len(), 3, "{table}");
        assert!(lines[0].starts_with("PHONE"));
        assert!(lines[1].starts_with("b553a6e0  wireguard  direct-lan  host -> host"), "{table}");
        assert!(lines[1].contains("4 ms (p50 3)"));
        assert!(lines[1].contains("45.3 kB/s"));
        assert!(lines[1].contains("120 B/s"));
        assert!(lines[1].trim_end().ends_with("2m"));
        assert!(lines[2].contains("turn") && lines[2].contains("relay -> ?"), "{table}");
    }

    #[test]
    fn a_stale_or_empty_board_says_so() {
        let empty = Board { written_at: 100, links: vec![] };
        assert_eq!(render(&empty, 101, Duration::from_secs(10)), "no phone is connected\n");
        assert!(render(&empty, 500, Duration::from_secs(10)).starts_with("no current report"));
    }

    #[test]
    fn the_file_round_trips_and_is_private() {
        let dir = tempfile::tempdir().unwrap();
        let board = Board {
            written_at: 5,
            links: vec![Entry::of("s", "p", 1, &report(PathLabel::TurnTls, None, None))],
        };
        write_board(dir.path(), &board).unwrap();
        assert_eq!(read(dir.path()).unwrap(), board);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join(FILE)).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        let out = cli(
            &["--json".into(), "--state-dir".into(), dir.path().display().to_string()],
            None,
            Path::new("/nope"),
        )
        .unwrap();
        assert!(out.contains("\"path\": \"turn-tls\""), "{out}");
        let missing = cli(&[], Some(dir.path().join("absent")), Path::new("/nope")).unwrap();
        assert!(missing.starts_with("no links.json"));
        assert!(cli(&["--bogus".into()], None, dir.path()).is_err());
    }

    #[test]
    fn with_no_directory_it_finds_each_apps_fresh_board() {
        let root = tempfile::tempdir().unwrap();
        let nightly = root.path().join("com.cmuxterm.app.nightly/cmux-mobile-host");
        let tagged = root.path().join("com.cmuxterm.app.debug.i29/6874-0/cmux-mobile-host");
        let old = root.path().join("com.cmuxterm.app.debug.old/cmux-mobile-host");
        let fresh = |path: PathLabel| Board {
            written_at: unix_now(),
            links: vec![Entry::of("s", "b553a6e0", unix_now(), &report(path, None, None))],
        };
        write_board(&nightly, &fresh(PathLabel::Turn)).unwrap();
        write_board(&tagged, &fresh(PathLabel::DirectLan)).unwrap();
        write_board(&old, &Board { written_at: 10, links: vec![] }).unwrap();
        std::fs::create_dir_all(root.path().join("unrelated")).unwrap();
        assert_eq!(find_boards(root.path()).len(), 3);
        let out = cli(&[], None, root.path()).unwrap();
        assert!(out.contains("com.cmuxterm.app.nightly:\nPHONE"), "{out}");
        assert!(out.contains("com.cmuxterm.app.debug.i29:"), "{out}");
        assert!(!out.contains("debug.old"), "stale boards are left out: {out}");
        let everything = cli(&["--all".into()], None, root.path()).unwrap();
        assert!(everything.contains("debug.old"), "{everything}");
        let json = cli(&["--json".into()], None, root.path()).unwrap();
        let parsed: BTreeMap<String, Board> = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed["com.cmuxterm.app.nightly"].links[0].path, "turn");
    }
}
