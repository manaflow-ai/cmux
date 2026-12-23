use std::sync::mpsc;
use std::time::Duration;

/// [`super::run_bounded`] with its own limit, for the output and again for the exit.
pub(in super::super) fn run_bounded_within(
    program: &str,
    args: &[&str],
    timeout: Duration,
) -> Option<(String, bool)> {
    use std::io::Read;
    // Its own process group, so a timeout kills it and anything it started
    // (a grandchild holding the pipe would keep the reader alive).
    let mut child = cmux_process::Command::new(program)
        .args(args)
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .process_group(0)
        .spawn()
        .ok()?;
    let group = child.id() as i32;
    let kill_group = |child: &mut cmux_process::Child| {
        // SAFETY: plain syscall; group is the child's own process group.
        unsafe { libc::killpg(group, libc::SIGKILL) };
        let _ = child.wait();
    };
    let Some(mut stdout) = child.stdout.take() else {
        kill_group(&mut child);
        return None;
    };
    // The output is read on a thread and handed over a channel: one bounded
    // recv_timeout. Then the exit status, bounded too.
    let (tx, rx) = mpsc::channel::<Option<String>>();
    let reader = std::thread::Builder::new().name("cu-pbs-read".into()).spawn(move || {
        let mut out = String::new();
        let _ = tx.send(stdout.read_to_string(&mut out).ok().map(|_| out));
    });
    let out = match reader {
        Ok(_) => rx.recv_timeout(timeout).ok().flatten(),
        Err(_) => None,
    };
    let Some(out) = out else {
        kill_group(&mut child);
        return None;
    };
    // The exit, bounded by an event wait (it reaps the child when it ends).
    match child.wait_timeout(timeout) {
        Ok(Some(status)) => Some((out, status.success())),
        _ => {
            kill_group(&mut child);
            None
        }
    }
}
