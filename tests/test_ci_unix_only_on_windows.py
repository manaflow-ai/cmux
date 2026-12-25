#!/usr/bin/env python3
"""scripts/ci/unix_only_on_windows.py names the unix-only uses cargo check --target x86_64-pc-windows-gnu
refuses (the 46 errors of job 139597585051, by kind) and stays quiet on the same code behind cfg(unix)."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import re
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("uow", ROOT / "scripts/ci/unix_only_on_windows.py")
uow = importlib.util.module_from_spec(SPEC)
sys.modules["uow"] = uow  # dataclasses look the module up while the class is built
SPEC.loader.exec_module(uow)

WORKSPACE = """
[workspace]
members = ["crates/*"]
[workspace.dependencies]
unixonly = { path = "crates/unixonly" }
gated = { path = "crates/gated" }
"""

APP_MANIFEST = """
[package]
name = "app"
version = "0.1.0"
[features]
default = []
extra = ["dep:optdep"]
[dependencies]
libc = "0.2"
unixonly.workspace = true
gated.workspace = true
optdep = { version = "1", optional = true }
[target.'cfg(unix)'.dependencies]
felt = { path = "../felt" }
"""

FILES = {
    "Cargo.toml": WORKSPACE,
    "crates/app/Cargo.toml": APP_MANIFEST,
    # A crate whose root is `#![cfg(unix)]`: empty on Windows (cmux-cloud-api).
    "crates/unixonly/Cargo.toml": '[package]\nname = "unixonly"\nversion = "0.1.0"\n',
    "crates/unixonly/src/lib.rs": "//! Unix only.\n#![cfg(unix)]\npub mod sessions {}\n",
    # A crate with a linux-only item, a fallback arm for another, and a feature-gated module.
    "crates/gated/Cargo.toml": '[package]\nname = "gated"\nversion = "0.1.0"\n[features]\nhttp = []\n',
    "crates/gated/src/lib.rs": textwrap.dedent("""
        #[cfg(target_os = "linux")]
        pub fn linux_only() {}
        #[cfg(unix)]
        pub fn this_device() {}
        #[cfg(not(unix))]
        pub fn this_device() {}
        #[cfg(feature = "http")]
        pub mod backend;
        pub fn everywhere() {}
    """),
    "crates/felt/Cargo.toml": '[package]\nname = "felt"\nversion = "0.1.0"\n',
    "crates/felt/src/lib.rs": "pub fn f() {}\n",
}


def scan(lib: str, extra: dict[str, str] | None = None) -> list[str]:
    with tempfile.TemporaryDirectory() as tmp:
        files = dict(FILES)
        files["crates/app/src/lib.rs"] = textwrap.dedent(lib)
        files.update(extra or {})
        for rel, text in files.items():
            path = Path(tmp, rel)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            rc = uow.main(["--root", tmp, "--crate", "crates/app"])
        lines = out.getvalue().splitlines()
        assert (rc == 1) == bool(lines), (rc, lines)
        return [ln.split(": ", 1)[1] for ln in lines]


class Finds(unittest.TestCase):
    def test_std_os_unix_and_fd(self):
        self.assertEqual(
            scan("use std::os::unix::fs::PermissionsExt;\nuse std::os::fd::AsRawFd;\nuse std::os::{unix::net, raw};\n"),
            ["`std::os::unix` is unix-only", "`std::os::fd` is unix-only", "`std::os::unix` is unix-only"],
        )

    def test_unix_sockets_by_net_path(self):
        found = scan("""
            async fn f() { tokio::net::UnixStream::connect("x").await.ok(); }
            use tokio::net::{TcpStream, UnixListener};
            // A crate's own Windows stand-in named UnixStream is not std's or tokio's.
            fn g(_: crate::router_socket::UnixStream) {}
        """)
        self.assertEqual(found, ["`net::UnixStream` is unix-only", "`net::UnixListener` is unix-only"])

    def test_libc_items_windows_lacks(self):
        found = scan("""
            fn a() -> libc::c_int { 0 }
            fn b(pid: libc::pid_t) { unsafe { libc::kill(pid, libc::SIGKILL); } }
            use libc::{c_void, winsize};
        """)
        self.assertEqual(found, [
            # One line's findings sort by text.
            "`libc::SIGKILL` is not in libc for windows-gnu",
            "`libc::kill` is not in libc for windows-gnu",
            "`libc::pid_t` is not in libc for windows-gnu",
            "`libc::winsize` is not in libc for windows-gnu",
        ])

    def test_dependencies_windows_does_not_get(self):
        found = scan("""
            use unixonly::sessions;
            fn f() { felt::f(); optdep::go(); }
            fn g() { gated::linux_only(); gated::backend::x(); gated::this_device(); gated::everywhere(); }
        """)
        self.assertEqual(len(found), 5, found)
        self.assertIn("crate `unixonly` is not built for Windows", found[0])
        self.assertIn("crate `felt` is not built for Windows (listed only under [target.'cfg(unix)'.dependencies])", found[1])
        self.assertIn("crate `optdep` is not built for Windows (an optional dependency", found[2])
        # this_device has a live arm and everywhere has no cfg: only these two are off.
        self.assertTrue(found[3].startswith("`gated::backend` is off on Windows (crates/gated/src/lib.rs:"), found[3])
        self.assertTrue(found[4].startswith("`gated::linux_only` is off on Windows"), found[4])

    def test_test_code_counts(self):
        # The Windows check runs `-p acpmux --all-targets`: cfg(test) modules and tests/ compile too.
        found = scan(
            "#[cfg(test)]\nmod tests;\n",
            {
                "crates/app/src/tests.rs": "use std::os::unix::fs::MetadataExt;\n",
                "crates/app/tests/it.rs": "fn f() { unsafe { libc::getuid(); } }\n",
            },
        )
        self.assertEqual(found, ["`std::os::unix` is unix-only", "`libc::getuid` is not in libc for windows-gnu"])

    def test_bench_without_main_on_windows(self):
        # turn_overhead at 037a5240: a `#![cfg(unix)]` harness = false bench has no main (E0601).
        found = scan("", {
            "crates/app/Cargo.toml": APP_MANIFEST + '[[bench]]\nname = "turn"\nharness = false\n',
            "crates/app/benches/turn.rs": "#![cfg(unix)]\nfn main() {}\n",
            "crates/app/benches/fine.rs": "#![cfg(unix)]\n#[test]\nfn t() {}\n",
            # The fix turn_overhead took: no main is needed where the file is empty.
            "crates/app/examples/no_main.rs": "#![cfg_attr(not(unix), no_main)]\n#![cfg(unix)]\nfn main() {}\n",
            "crates/app/examples/ok.rs": "#[cfg(unix)]\nfn main() {}\n#[cfg(not(unix))]\nfn main() {}\n",
        })
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("no `main` on Windows"), found)

    def test_cfg_bang_does_not_hide_code(self):
        self.assertEqual(scan("fn f() { if cfg!(unix) { let _ = libc::getuid(); } }\n"),
                         ["`libc::getuid` is not in libc for windows-gnu"])

    def test_github_annotations(self):
        with tempfile.TemporaryDirectory() as tmp:
            for rel, text in {**FILES, "crates/app/src/lib.rs": "use std::os::fd::RawFd;\n"}.items():
                Path(tmp, rel).parent.mkdir(parents=True, exist_ok=True)
                Path(tmp, rel).write_text(text)
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(uow.main(["--root", tmp, "--crate", "crates/app", "--github"]), 1)
            self.assertTrue(out.getvalue().startswith("::error file=crates/app/src/lib.rs,line=1,"), out.getvalue())


    def test_crate_modules_and_items_behind_cfg_unix(self):
        # The cmux-tui class (75 errors of the windows-gnu check): live code names a module or item of
        # the crate that exists only under cfg(unix).
        found = scan(
            """
            #[cfg(unix)]
            mod hub;
            #[cfg(unix)]
            pub(crate) fn machines() {}
            mod cli;
            pub fn top() { hub::serve(); machines(); }
            """,
            {
                "crates/app/src/hub.rs": "pub fn serve() {}\n",
                "crates/app/src/cli.rs": textwrap.dedent("""
                    use super::{hub, top};
                    fn a() { crate::hub::serve(); super::machines(); }
                    mod deeper {
                        fn b() { super::super::hub::serve(); }
                    }
                """),
            },
        )
        hub = "`hub` is declared only under a cfg Windows does not set (crates/app/src/lib.rs:3)"
        machines = "`machines` is declared only under a cfg Windows does not set (crates/app/src/lib.rs:5)"
        # cli.rs: `use super::{hub, ..}`, `crate::hub`, `super::machines`, `super::super::hub`; lib.rs:
        # the bare `hub::` and `machines(` beside their declarations.
        self.assertEqual(sorted(found), sorted([hub] * 4 + [machines] * 2))

class Quiet(unittest.TestCase):
    def test_if_let_with_turbofish_behind_cfg_unix(self):
        # startup_env.rs: the turbofish's comma (`Result<Vec<_>, _>`) past `=` ended the
        # statement early, so the `{ .. }` body read as live code on Windows.
        self.assertEqual(scan("""
            fn f() {
                #[cfg(unix)]
                if let Ok(args) =
                    std::env::args_os().map(|a| a.into_string()).collect::<Result<Vec<_>, _>>()
                {
                    let _ = (args, std::os::unix::fs::PermissionsExt::from_mode(0o700));
                }
                let ok = 1 < 2;
            }
            fn g() { let _ = std::os::unix::fs::PermissionsExt::from_mode(0o700); }
        """), ["`std::os::unix` is unix-only"])

    def test_items_behind_cfg_unix(self):
        self.assertEqual(scan("""
            #[cfg(unix)]
            use std::os::unix::fs::PermissionsExt;
            #[cfg(unix)]
            fn kill(pid: libc::pid_t) {
                unsafe { libc::kill(pid, libc::SIGKILL) };
            }
            #[cfg(not(windows))]
            impl Foo {
                fn f() { felt::f(); }
            }
            #[cfg(all(unix, not(target_os = "macos")))]
            struct S { fd: std::os::fd::OwnedFd }
            fn g() {
                #[cfg(unix)]
                let _p = std::os::unix::fs::PermissionsExt::from_mode(0o700);
                #[cfg(unix)]
                {
                    let _ = tokio::net::UnixStream::connect("x");
                }
                let _v = vec![
                    #[cfg(unix)]
                    libc::SIGTERM,
                    0,
                ];
                match 1 {
                    #[cfg(unix)]
                    1 => { unixonly::sessions::x(); }
                    _ => {}
                }
                gated::this_device();
                // A turbofish comma past the `=` does not end the statement (startup_env.rs:84).
                #[cfg(unix)]
                if let Ok(args) =
                    std::env::args_os().map(|a| a.into_string()).collect::<Result<Vec<_>, _>>()
                {
                    unsafe { std::os::unix::ffi::OsStrExt::as_bytes(&args) };
                }
            }
            struct T {
                #[cfg(unix)]
                fd: std::os::fd::RawFd,
                n: u8,
            }
            #[cfg(feature = "extra")]
            fn h() { optdep::go(); }
            fn k() {
                #[cfg(unix)]
                if let Ok(args) =
                    std::env::args_os().map(|a| a.into_string()).collect::<Result<Vec<_>, _>>()
                {
                    unixonly::take(&args);
                }
            }
        """), [])

    def test_module_files_behind_cfg_unix(self):
        self.assertEqual(scan(
            """
            #[cfg(unix)]
            mod pty;
            #[cfg(all(test, unix))]
            mod unix_tests;
            #[cfg(test)]
            #[cfg(target_os = "linux")]
            #[path = "linux_tests.rs"]
            mod linux_only_tests;
            mod outer {
                #[cfg(unix)]
                pub mod inner;
            }
            mod inner_file;
            """,
            {
                "crates/app/src/pty.rs": "use std::os::fd::OwnedFd;\nfn f() { unsafe { libc::openpty(); } }\n",
                "crates/app/src/unix_tests.rs": "use std::os::unix::fs::MetadataExt;\n",
                "crates/app/src/linux_tests.rs": "fn f() { unsafe { libc::getrusage(); } }\n",
                "crates/app/src/outer/inner.rs": "use std::os::unix::net::UnixStream;\n",
                "crates/app/src/inner_file.rs": "//! use std::os::unix::fs;\n#![cfg(unix)]\nuse std::os::unix::fs;\n",
            },
        ), [])

    def test_crate_items_with_a_windows_arm(self):
        self.assertEqual(scan(
            """
            #[cfg(unix)]
            mod sock;
            #[cfg(not(unix))]
            mod sock { pub fn bind() {} }
            #[cfg(unix)]
            pub fn commit() -> Option<u8> { None }
            #[cfg(not(unix))]
            pub fn commit() -> Option<u8> { None }
            #[cfg(unix)]
            fn bind_unix() {}
            #[cfg(not(unix))]
            pub use stub::{bind_unix, serve_unix};
            mod stub { pub fn bind_unix() {} pub fn serve_unix() {} }
            #[cfg(unix)]
            fn serve_unix() {}
            mod time;
            #[cfg(unix)]
            mod only_unix_caller;
            pub fn f() {
                sock::bind(); commit(); bind_unix(); serve_unix();
                let _ = time::now();
                #[cfg(unix)]
                only_unix_caller::go();
                match 1 {
                    #[cfg(unix)]
                    1 if only_unix_caller::ready() => {}
                    _ => {}
                }
            }
            #[cfg(test)]
            struct Fence<F>(F);
            impl S {
                #[cfg(test)]
                fn spawn<W>(w: W) -> u8
                where
                    W: Send,
                {
                    let _ = Fence(w);
                    0
                }
            }
            struct S;
            """,
            {
                "crates/app/src/sock.rs": "pub fn bind() {}\n",
                "crates/app/src/time.rs": "pub fn now() {}\n",
                "crates/app/src/only_unix_caller.rs": "pub fn go() {}\npub fn ready() -> bool { true }\n",
            },
        ), [])

    def test_comments_and_strings(self):
        self.assertEqual(scan(r'''
            // std::os::unix::fs, libc::kill
            /* tokio::net::UnixStream */
            /// See `libc::openpty`.
            const S: &str = "std::os::fd::OwnedFd libc::pid_t";
            const R: &str = r#"felt::f() "quoted" libc::fork"#;
            const C: char = '"';
            fn f<'a>(x: &'a str) -> &'a str { x }
        '''), [])

    def test_windows_arm(self):
        self.assertEqual(scan("""
            #[cfg(windows)]
            fn f() -> libc::c_int { 0 }
            #[cfg(any(windows, target_os = "linux"))]
            fn g() -> libc::c_void { todo!() }
        """), [])


class BuildScriptCfgs(unittest.TestCase):
    def test_acpmux_shard_cfgs_count_as_set(self):
        self.assertEqual(scan("""
            #[cfg(all(test, acpmux_tests_server))]
            mod tests {
                fn f() { use std::os::unix::fs::PermissionsExt; }
            }
        """), ["`std::os::unix` is unix-only"])

    def test_names_match_acpmux_build_rs(self):
        build = (ROOT / "cmux-tui/crates/acpmux/build.rs").read_text()
        shards = re.search(r"const SHARDS: \[&str; \d+\] = \[([^\]]*)\]", build).group(1)
        names = {f"acpmux_tests_{s}" for s in re.findall(r'"(\w+)"', shards)}
        self.assertEqual(uow.BUILD_SCRIPT_CFG_NAMES, names)


class Speed(unittest.TestCase):
    def test_real_acpmux_under_budget(self):
        # The gate's budget: it reads acpmux, cmux-fault, cmux-tui-core and cmux-tui (about 6,000 files, 80 MB; with cmux-host and cmux-browser-host, every crate cmux-tui-windows-check builds) in
        # seconds. The budget is the gate's own CPU time, not wall time: base linux runs this step beside as many
        # others as the runner has CPUs, and there the same scan took 31 s and 45 s of wall time on 14 s of CPU
        # (feat-cmux-next afdbcbe95 and 1236db9c2, 11-29), so a wall-clock budget measured the runner's load.
        # Reading cmux-host, cmux-browser-host and cmux-tui-lib too took it from 17 s to 20 s here; STRIP_RE's
        # literal-first branches brought it to 15.5 s (11-29), so the budget stayed.
        import time
        crate = ROOT / "cmux-tui/crates/acpmux"
        if not (crate / "Cargo.toml").exists():
            self.skipTest("no acpmux in this checkout")
        start = time.process_time()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            uow.main(["--root", str(ROOT)])
        self.assertLess(time.process_time() - start, 20.0)


class Coverage(unittest.TestCase):
    def test_scans_every_crate_the_windows_check_builds(self):
        # 2026-11-27: cmux-host broke cmux-tui-windows-check after merge (std::os::unix in
        # agent_home_pull.rs) while this gate stayed green, as it did not read cmux-host. Every
        # `-p CRATE` the post-merge check compiles is read on the PR.
        workflow = (ROOT / ".github/workflows/cmux-tui-windows-check.yml").read_text(encoding="utf-8")
        loop = workflow.split("for targets in", 1)[1].split("; do", 1)[0]
        checked = set(re.findall(r"-p ([A-Za-z0-9_-]+)", loop))
        self.assertIn("cmux-host", checked)
        scanned = {Path(d).name for d in uow.DEFAULT_CRATES}
        self.assertEqual(sorted(checked - scanned), [], "add these to DEFAULT_CRATES")
        steps = (ROOT / "ci/steps.toml").read_text(encoding="utf-8")
        step = steps.split("[step.unix-only-on-windows]", 1)[1].split("\n[step.", 1)[0]
        for crate_dir in uow.DEFAULT_CRATES:
            self.assertIn(f'"{crate_dir}/**"', step, "ci/steps.toml inputs miss this crate")

    def test_computer_use_has_windows_source_preflight(self):
        # The explicit scan is temporary until the canonical default crate set
        # includes Computer Use. Require exactly one scan in either arrangement.
        import tomllib

        crate = "cmux-tui/crates/cmux-computer-use"
        step = tomllib.loads((ROOT / "ci/steps.toml").read_text(encoding="utf-8"))["step"]["unix-only-on-windows"]
        self.assertIn(f"{crate}/**", step["inputs"])
        commands = [line.strip() for line in step["run"].splitlines()]
        default = "python3 -I scripts/ci/unix_only_on_windows.py --github || rc=1"
        explicit = f"python3 -I scripts/ci/unix_only_on_windows.py --github --crate {crate} || rc=1"
        self.assertEqual(commands.count(default), 1, "keep the default scanner invocation")
        self.assertEqual(commands.count('exit "$rc"'), 1, "propagate scan failures")
        self.assertEqual(
            int(crate in uow.DEFAULT_CRATES) + commands.count(explicit),
            1,
            "Computer Use must be scanned exactly once, explicitly or in DEFAULT_CRATES",
        )

    def test_real_cmux_host_is_clean(self):
        # The fixed red itself: agent_home_pull's spawn and tests sit behind cfg(unix).
        crate = ROOT / "cmux-tui/crates/cmux-host"
        if not (crate / "Cargo.toml").exists():
            self.skipTest("no cmux-host in this checkout")
        tree = uow.Tree(str(ROOT), None)
        with open(uow.LIBC_LIST, encoding="utf-8") as f:
            libc_ok = {ln.strip() for ln in f if ln.strip() and not ln.startswith("#")}
        self.assertEqual(uow.scan(tree, "cmux-tui/crates/cmux-host", libc_ok), [])


if __name__ == "__main__":
    os.chdir(ROOT)
    unittest.main()
