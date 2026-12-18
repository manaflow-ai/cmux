use std::time::Instant;

use super::*;

#[test]
fn only_canonical_mode_without_echo_is_a_password_prompt() {
    assert!(is_password_mode(true, false));
    // A line editor (zsh's zle, readline) turns canonical mode off: never a prompt.
    assert!(!is_password_mode(false, false));
    assert!(!is_password_mode(true, true));
    assert!(!is_password_mode(false, true));
}

/// The master reads the slave's termios, the way Ghostty's termio reads it.
#[cfg(unix)]
#[test]
fn a_pty_master_reads_echo_off_on_its_slave() {
    let mut master: libc::c_int = -1;
    let mut slave: libc::c_int = -1;
    // SAFETY: out-pointers to live locals; no name buffer, default termios and size.
    let opened = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
        )
    };
    assert_eq!(opened, 0, "openpty: {}", std::io::Error::last_os_error());
    let set_echo = |on: bool| {
        let mut termios = std::mem::MaybeUninit::<libc::termios>::zeroed();
        // SAFETY: live descriptor and a zeroed out-buffer.
        assert_eq!(unsafe { libc::tcgetattr(slave, termios.as_mut_ptr()) }, 0);
        // SAFETY: tcgetattr filled it.
        let mut termios = unsafe { termios.assume_init() };
        termios.c_lflag |= libc::ICANON;
        if on {
            termios.c_lflag |= libc::ECHO;
        } else {
            termios.c_lflag &= !libc::ECHO;
        }
        // SAFETY: live descriptor and a valid termios.
        assert_eq!(unsafe { libc::tcsetattr(slave, libc::TCSANOW, &termios) }, 0);
    };
    set_echo(true);
    assert_eq!(read_password_mode(master), PasswordInputRead::NoPrompt);
    set_echo(false);
    assert_eq!(read_password_mode(master), PasswordInputRead::Prompt);
    set_echo(true);
    assert_eq!(read_password_mode(master), PasswordInputRead::NoPrompt);
    // SAFETY: both descriptors are this test's and closed once.
    unsafe {
        libc::close(slave);
        libc::close(master);
    }
}

/// The next `PasswordInputChanged` for `surface` within 10 s.
fn next_change(events: &MuxEventReceiver, surface: SurfaceId) -> Option<bool> {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return None;
        }
        if let Ok(MuxEvent::PasswordInputChanged { surface: changed, active }) =
            events.recv_timeout(remaining)
            && changed == surface
        {
            return Some(active);
        }
    }
}

/// A program that turns echo off (as sudo does for its prompt) makes the daemon report a
/// password prompt for its terminal, and turning echo back on ends it.
#[cfg(unix)]
#[test]
fn a_shell_that_turns_echo_off_reports_a_password_prompt_and_its_end() {
    let mux = Mux::new(
        "password-input-test",
        SurfaceOptions {
            command: Some(vec![
                "/bin/sh".to_string(),
                "-c".to_string(),
                "stty -echo; printf 'Password:'; sleep 1; stty echo; printf '\\r\\n'; exec sleep 600"
                    .to_string(),
            ]),
            ..SurfaceOptions::default()
        },
    );
    let events = mux.subscribe();
    let surface = mux.new_workspace(None, Some((40, 4))).expect("terminal");
    assert_eq!(next_change(&events, surface.id), Some(true), "no prompt reported");
    assert!(mux.password_input_for_attach(surface.id), "an attach now starts at the prompt");
    assert_eq!(next_change(&events, surface.id), Some(false), "the prompt's end not reported");
    assert!(!mux.password_input_for_attach(surface.id));
    mux.shutdown();
}
