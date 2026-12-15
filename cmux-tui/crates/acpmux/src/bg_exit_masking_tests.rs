use super::{check, check_end};

fn warns(cmd: &str) -> String {
    check(cmd).unwrap_or_else(|| panic!("expected a warning for {cmd:?}"))
}

fn quiet(cmd: &str) {
    assert_eq!(check(cmd), None, "expected no warning for {cmd:?}");
}

/// The 2026-11-11 wrapper: the exit is the echo's, not cmux-ci's.
#[test]
fn the_echo_of_its_exit_wrapper_warns() {
    let cmd = r#"cmux-ci test -- python3 x.py > /tmp/log 2>&1; echo "cmux-ci exit $?" >> /tmp/log"#;
    assert_eq!(warns(cmd), "last stage is echo");
    assert_eq!(warns("make test\nprintf 'done\\n'"), "last stage is printf");
    assert_eq!(warns("cargo test; true"), "last stage is true");
    assert_eq!(warns("cargo test; exit 0"), "last stage is exit 0");
    assert_eq!(warns("cmux-ci test -- x && echo ok; :"), "last stage is :");
}

#[test]
fn or_true_warns() {
    assert_eq!(warns("cmux-ci test -- x || true"), "|| true hides a failure");
    assert_eq!(warns("cmux-ci test -- x || :"), "|| : hides a failure");
    assert_eq!(warns("cmux-ci test -- x > log 2>&1 || echo failed"), "|| echo hides a failure");
    assert_eq!(warns("set -e; cargo test || exit 0"), "|| exit 0 hides a failure");
}

#[test]
fn a_pipeline_without_pipefail_warns() {
    assert_eq!(
        warns("cmux-ci test -- python3 x.py | tee log"),
        "pipeline without pipefail, so the exit is tee's"
    );
    assert_eq!(
        warns("cargo test 2>&1 |& tail -50"),
        "pipeline without pipefail, so the exit is tail's"
    );
    // set -e alone does not cover a pipe, and it makes an earlier pipeline's exit matter.
    assert_eq!(
        warns("set -e; make | tee log; ls"),
        "pipeline without pipefail, so the exit is tee's"
    );
    // pipefail turned off again.
    assert!(check("set -o pipefail; set +o pipefail; make | tee log").is_some());
}

#[test]
fn a_clean_command_does_not_warn() {
    quiet("set -o pipefail; cmux-ci test -- python3 x.py | tee log");
    quiet("set -euo pipefail; cmux-ci test -- python3 x.py | tee log");
    quiet("set -eo pipefail\ncargo test 2>&1 | tail -50");
    quiet("cmux-ci test -- x");
    quiet("cmux-ci test -- x > log 2>&1");
    quiet("cd /tmp && cargo test");
    quiet("cargo build && echo built");
    quiet("echo hello");
    quiet("echo starting; cargo test");
    quiet("cargo test; rc=$?; echo \"exit $rc\" >> log; exit $rc");
    quiet("cargo test || exit 1; echo ran");
    quiet("set -e; cargo test; echo done");
    quiet("rm -f log || true; cmux-ci test -- x");
    quiet("echo x | cmux-ci test -- y");
    quiet("cat list | xargs cargo test");
    quiet("cargo test; exit");
    quiet("FOO=1 cargo test");
    quiet("");
    quiet("# just a comment\ncargo test # trailing");
}

/// Quoted operators are words, not operators.
#[test]
fn quoted_operators_are_words() {
    quiet(r#"cmux-ci test -- python3 -c 'print(1); exit(0)'"#);
    quiet(r#"git commit -m "fix: a | b; echo" "#);
    quiet(r#"grep -E 'a|b' file"#);
    quiet(r#"echo "a; b" > x; cargo test"#);
    quiet("printf '%s\\n' x\\;y");
    quiet(r#"cargo test --message "$(git log -1 | head -1)""#);
    quiet("cargo test `echo a | tr a b`");
    assert_eq!(warns(r#"cargo test "a|b"; echo 'x; y'"#), "last stage is echo");
}

/// A `bash -c` payload is read when it is a literal; one that expands is not.
#[test]
fn a_bash_c_payload_is_read_when_literal() {
    assert_eq!(warns(r#"bash -c 'cmux-ci test -- x; echo "exit $?"'"#), "last stage is echo");
    assert_eq!(
        warns("bash -lc \"cargo test | tee log\""),
        "pipeline without pipefail, so the exit is tee's"
    );
    quiet("bash -o pipefail -c 'cargo test | tee log'");
    quiet("bash -euo pipefail -c 'cargo test | tee log'");
    quiet(r#"bash -c "cargo test $ARGS; echo done""#);
    quiet("bash script.sh");
    quiet("bash -c 'cargo test'");
    assert_eq!(warns("bash -c 'cargo test' || true"), "|| true hides a failure");
}

/// An ANSI-C quoted payload (`$'...'`) is decoded and read like any literal; one with an
/// escape it does not decode (`\x`, `\u`, octal, `\c`) is not read.
#[test]
fn an_ansi_c_payload_is_decoded_and_read() {
    assert_eq!(warns("bash -c $'false; echo done'"), "last stage is echo");
    assert_eq!(warns("bash -c $'cargo test\\necho \\'done\\''"), "last stage is echo");
    assert_eq!(
        warns("bash -c $'cargo test\\t| tee log'"),
        "pipeline without pipefail, so the exit is tee's"
    );
    quiet("bash -c $'cargo test'");
    quiet("bash -c $'cargo test \\x7c tee log'");
    quiet("bash -o pipefail -c $'cargo test | tee log'");
    quiet("printf $'%s\\n' a; cargo test");
}

/// `set -e` does not exit on a failure left of `&&` or `||` (bash's errexit exceptions), so a
/// failing command there is still hidden by a last-stage echo.
#[test]
fn errexit_does_not_cover_the_left_of_an_and_or() {
    assert_eq!(warns("set -e; false && echo skipped; echo done"), "last stage is echo");
    assert_eq!(
        warns("set -euo pipefail\ncargo build || cargo clean\necho done"),
        "last stage is echo"
    );
    quiet("set -e; false; echo done");
    quiet("set -e; cargo test || exit 1; echo done");
    quiet("set -e; cd x && cargo test; echo done");
    quiet("set -e; echo a && cargo test; echo done");
}

/// A heredoc's body is skipped: its `|` and `;` are text.
#[test]
fn heredoc_bodies_are_skipped() {
    quiet("cat > x.py <<'EOF'\nprint('a | b'); exit 0\nEOF\npython3 x.py");
    quiet("python3 - <<-EOF\n\tprint(1) || true\n\tEOF\n");
    assert_eq!(warns("cat > x <<EOF\nhi\nEOF\ncargo test; echo done"), "last stage is echo");
    // No end delimiter: not read.
    quiet("cat <<EOF\ncargo test | tee\n");
}

/// What it does not follow gives no warning (module docs).
#[test]
fn what_it_cannot_read_does_not_warn() {
    quiet("(cargo test; echo done)");
    quiet("{ cargo test; echo done; }");
    quiet("if cargo test; then echo ok; fi");
    quiet("for i in 1 2; do cargo test; done; echo done");
    quiet("[[ -f x ]] || true");
    quiet("cargo test 'unbalanced");
    quiet("cargo test; echo done &");
    quiet("case x in a) echo;; esac");
}

/// A command that echoes its own `$?` (or redirects its last echo) wrote its status down: the end
/// notice is quiet, the start still warns.
#[test]
fn an_end_that_records_its_status_is_quiet() {
    let cmd = r#"cmux-ci test -- python3 x.py > /tmp/log 2>&1; echo "cmux-ci exit $?" >> /tmp/log"#;
    assert_eq!(check_end(cmd), None);
    assert_eq!(warns(cmd), "last stage is echo");
    assert_eq!(check_end("make test; echo done >> log"), None);
    assert_eq!(check_end("make test; echo \"rc $?\""), None);
}

#[test]
fn an_end_that_hides_its_exit_still_warns() {
    assert_eq!(check_end("make test; echo done").as_deref(), Some("last stage is echo"));
    assert_eq!(check_end("make test; true").as_deref(), Some("last stage is true"));
    assert_eq!(check_end("make test || true").as_deref(), Some("|| true hides a failure"));
}
