//! `skew` strings of the CLI catalog (English and Japanese): the version
//! skew re-exec line and its refusals (cli/skew.rs). `{…}` fields are
//! replaced at the call site; the fix command stays literal.

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct SkewMessages {
    /// `{own}` this CLI's build, `{daemon}` the daemon's build, `{cli}` its CLI.
    pub reexec: &'static str,
    /// `{daemon}` the daemon's build, `{why}` a refusal below, `{fix}` the command.
    pub refused: &'static str,
    pub loop_guard: &'static str,
    pub same_build: &'static str,
    /// `{uid}`.
    pub other_user: &'static str,
    pub not_the_daemon: &'static str,
    pub not_absolute: &'static str,
    pub not_regular_file: &'static str,
    pub not_in_cmux_bundle: &'static str,
    pub other_install_family: &'static str,
    /// `{path}`.
    pub writable: &'static str,
    /// `{path}`.
    pub other_owner: &'static str,
    /// `{why}`.
    pub team_id: &'static str,
    /// `{why}`.
    pub unreadable: &'static str,
    /// `{path}`, `{error}`.
    pub could_not_run: &'static str,
    /// A daemon without the session journal (cli/wire.rs).
    pub journal_unsupported: &'static str,
    /// A tunnel socket to another machine's daemon of another build:
    /// `{daemon}`, `{own}`, `{fix}` (`cmux remote ssh … --upgrade`).
    pub remote_build: &'static str,
    /// The same without a recorded SSH route: `{daemon}`, `{own}`.
    pub remote_build_no_ssh: &'static str,
    /// A daemon of an older build refused an operation it does not know
    /// (cli/older_daemon.rs): `{daemon}` its release, `{build}` its commit,
    /// `{own}` this release, `{operation}`, `{fix}` the restart command.
    pub older_daemon: &'static str,
    /// The same when the daemon's socket is not known (no `{fix}`).
    pub older_daemon_no_socket: &'static str,
    /// A daemon of a newer build refused an operation: this CLI is the stale
    /// one. `{daemon}`, `{build}`, `{own}`, `{own_build}`, `{operation}`,
    /// `{fix}` this command run with the daemon's own CLI.
    pub newer_daemon: &'static str,
    /// The same when the daemon does not name its CLI (no `{fix}`).
    pub newer_daemon_no_cli: &'static str,
    /// A daemon of another build, order unknown: `{daemon}`, `{build}`,
    /// `{own}`, `{own_build}`, `{operation}`.
    pub other_build_daemon: &'static str,
    /// The same when the daemon did not say its build: `{own}`, `{own_build}`, `{operation}`.
    pub unknown_daemon: &'static str,
    /// `{build}` of a daemon that has no build stamp.
    pub unknown_build: &'static str,
}

pub(super) fn english() -> SkewMessages {
    cmux_embed::packed_struct!(SkewMessages {
        reexec: "cmux: this CLI (build {own}) does not match the daemon (build {daemon}); running the daemon's CLI {cli}",
        refused: "cmux: the daemon runs build {daemon}, and this CLI did not run the daemon's CLI by itself ({why}); this keeps the daemon and its terminals running; fix: {fix}",
        loop_guard: "this CLI was already started by a re-exec",
        same_build: "the daemon is this build",
        other_user: "the daemon runs as uid {uid}",
        not_the_daemon: "the socket peer is not the daemon process",
        not_absolute: "the daemon's CLI path is not absolute",
        not_regular_file: "the daemon's CLI is not a regular file",
        not_in_cmux_bundle: "the daemon's CLI is not inside a cmux app's Contents/Resources/bin",
        other_install_family: "the daemon's CLI belongs to another cmux install family",
        writable: "{path} is writable by group or other",
        other_owner: "{path} belongs to another user",
        team_id: "the daemon's CLI is not signed by this build's team: {why}",
        unreadable: "the daemon's CLI cannot be checked: {why}",
        could_not_run: "cmux: could not run {path}: {error}",
        journal_unsupported: "resident session does not support journal subscriptions; restart it with this cmux-tui binary",
        remote_build: "cmux: this socket reaches a daemon on another machine that runs build {daemon} (this CLI is build {own}); a remote daemon's CLI is never run from here; fix: {fix}",
        remote_build_no_ssh: "cmux: this socket reaches a daemon on another machine that runs build {daemon} (this CLI is build {own}); a remote daemon's CLI is never run from here; install build {own} of cmux-tui on that machine",
        older_daemon: "daemon {daemon} ({build}) is older than this cmux {own} and does not know {operation}; run `{fix}` to upgrade it, terminals are kept",
        older_daemon_no_socket: "daemon {daemon} ({build}) is older than this cmux {own} and does not know {operation}; run `cmux daemon restart --socket` with that daemon's socket to upgrade it, terminals are kept",
        newer_daemon: "daemon {daemon} ({build}) is newer than this cmux {own} ({own_build}) and refused {operation}; run it with the daemon's own cmux: `{fix}`",
        newer_daemon_no_cli: "daemon {daemon} ({build}) is newer than this cmux {own} ({own_build}) and refused {operation}; run it with the cmux of the daemon's build",
        other_build_daemon: "daemon {daemon} ({build}) is another build than this cmux {own} ({own_build}) and refused {operation}; use the cmux of the daemon's build",
        unknown_daemon: "the daemon refused {operation} and did not say its build; it may be another build than this cmux {own} ({own_build}); `cmux daemon status` shows its build",
        unknown_build: "unknown build",
    })
}

pub(super) fn japanese() -> SkewMessages {
    cmux_embed::packed_struct!(SkewMessages {
        reexec: "cmux: この CLI (ビルド {own}) はデーモン (ビルド {daemon}) と一致しません。デーモンの CLI {cli} を実行します",
        refused: "cmux: デーモンはビルド {daemon} で動いていますが、この CLI はデーモンの CLI を自動では実行しませんでした ({why})。デーモンとターミナルを止めずに実行できます。修正: {fix}",
        loop_guard: "この CLI はすでに再実行で起動されています",
        same_build: "デーモンはこのビルドです",
        other_user: "デーモンは uid {uid} で動いています",
        not_the_daemon: "ソケットの相手はデーモンのプロセスではありません",
        not_absolute: "デーモンの CLI のパスが絶対パスではありません",
        not_regular_file: "デーモンの CLI は通常のファイルではありません",
        not_in_cmux_bundle: "デーモンの CLI は cmux アプリの Contents/Resources/bin の中にありません",
        other_install_family: "デーモンの CLI は別の cmux インストール系統のものです",
        writable: "{path} はグループまたは他のユーザーが書き込めます",
        other_owner: "{path} は別のユーザーのものです",
        team_id: "デーモンの CLI はこのビルドのチームで署名されていません: {why}",
        unreadable: "デーモンの CLI を確認できません: {why}",
        could_not_run: "cmux: {path} を実行できませんでした: {error}",
        journal_unsupported: "常駐セッションはジャーナルの購読に対応していません。この cmux-tui バイナリで再起動してください",
        remote_build: "cmux: このソケットの先は別のマシンのデーモンで、ビルド {daemon} で動いています (この CLI はビルド {own})。リモートのデーモンの CLI はここからは実行しません。修正: {fix}",
        remote_build_no_ssh: "cmux: このソケットの先は別のマシンのデーモンで、ビルド {daemon} で動いています (この CLI はビルド {own})。リモートのデーモンの CLI はここからは実行しません。そのマシンに cmux-tui のビルド {own} をインストールしてください",
        older_daemon: "デーモン {daemon} ({build}) はこの cmux {own} より古く、{operation} を知りません。`{fix}` を実行してアップグレードしてください。ターミナルは保持されます",
        older_daemon_no_socket: "デーモン {daemon} ({build}) はこの cmux {own} より古く、{operation} を知りません。そのデーモンのソケットを指定して `cmux daemon restart --socket` を実行してアップグレードしてください。ターミナルは保持されます",
        newer_daemon: "デーモン {daemon} ({build}) はこの cmux {own} ({own_build}) より新しく、{operation} を拒否しました。デーモン自身の cmux で実行してください: `{fix}`",
        newer_daemon_no_cli: "デーモン {daemon} ({build}) はこの cmux {own} ({own_build}) より新しく、{operation} を拒否しました。デーモンと同じビルドの cmux で実行してください",
        other_build_daemon: "デーモン {daemon} ({build}) はこの cmux {own} ({own_build}) と別のビルドで、{operation} を拒否しました。デーモンと同じビルドの cmux を使ってください",
        unknown_daemon: "デーモンは {operation} を拒否し、ビルドを報告しませんでした。この cmux {own} ({own_build}) と別のビルドの可能性があります。`cmux daemon status` でビルドを確認できます",
        unknown_build: "不明なビルド",
    })
}
