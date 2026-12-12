//! A holder that outlives its login session (a logout or WindowServer
//! restart whose SIGTERM missed it) ends at the next daemon's connect, so
//! the daemon starts a holder in the current session. Before, every new
//! shell started without user lookups: login(1) said "Login incorrect".
//! Its own test binary: the test takes this process's bootstrap port away.

#![cfg(target_vendor = "apple")]

use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::mpsc;
use std::time::Duration;

use cmux_holder::holder::{Holder, session_services_reachable};

mod support;

unsafe extern "C" {
    static mach_task_self_: libc::mach_port_t;
    fn task_set_special_port(
        task: libc::mach_port_t,
        which: libc::c_int,
        port: libc::mach_port_t,
    ) -> libc::kern_return_t;
    fn mach_port_allocate(
        task: libc::mach_port_t,
        right: libc::c_uint,
        name: *mut libc::mach_port_t,
    ) -> libc::kern_return_t;
    fn mach_port_insert_right(
        task: libc::mach_port_t,
        name: libc::mach_port_t,
        right: libc::mach_port_t,
        kind: libc::c_uint,
    ) -> libc::kern_return_t;
    fn mach_port_mod_refs(
        task: libc::mach_port_t,
        name: libc::mach_port_t,
        right: libc::c_uint,
        delta: libc::c_int,
    ) -> libc::kern_return_t;
}

/// Makes this task's bootstrap port a dead name, as a logout leaves it: a
/// send right whose receive right is gone.
fn kill_bootstrap_port() {
    const MACH_PORT_RIGHT_RECEIVE: libc::c_uint = 1;
    const MACH_MSG_TYPE_MAKE_SEND: libc::c_uint = 20;
    const TASK_BOOTSTRAP_PORT: libc::c_int = 4;
    // SAFETY: each call works on a port name this test owns.
    unsafe {
        let task = mach_task_self_;
        let mut port = 0;
        assert_eq!(mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &mut port), 0);
        assert_eq!(mach_port_insert_right(task, port, port, MACH_MSG_TYPE_MAKE_SEND), 0);
        assert_eq!(task_set_special_port(task, TASK_BOOTSTRAP_PORT, port), 0);
        assert_eq!(mach_port_mod_refs(task, port, MACH_PORT_RIGHT_RECEIVE, -1), 0);
    }
}

#[test]
fn a_holder_whose_login_session_ended_ends_at_the_next_connect() {
    assert!(session_services_reachable(), "the test runs in a live login session");
    let socket = support::unique_dir("cmse").join("h.sock");
    let (ready, started) = mpsc::channel();
    let (done, ended) = mpsc::channel();
    let path = socket.clone();
    std::thread::spawn(move || {
        let mut holder = Holder::new(UnixListener::bind(&path).unwrap(), [7; 32]).unwrap();
        ready.send(()).unwrap();
        done.send(holder.run().is_ok()).unwrap();
    });
    started.recv().unwrap();

    // The login session ends: this process's bootstrap port dies.
    kill_bootstrap_port();
    assert!(!session_services_reachable());

    let _connect = UnixStream::connect(&socket).unwrap();
    let ended = ended.recv_timeout(Duration::from_secs(5));
    assert_eq!(ended, Ok(true), "the holder ends at the connect");
    assert!(!socket.exists(), "the holder removed its socket");
}
