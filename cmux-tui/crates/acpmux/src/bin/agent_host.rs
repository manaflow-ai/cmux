//! `acpmux-agent-host`: the `__agent-host` process alone (memory-per-chat cut 3).
//! One runs per chat; holding only the host's closure keeps the relocated
//! pages each copy dirties at load small. The daemon starts it when it sits
//! next to the acpmux executable (`agent_host::link`), else `acpmux __agent-host`.

fn main() -> anyhow::Result<()> {
    // The daemon starts this file only when it carries the daemon's own build: reading the
    // stamp here keeps acpmux-build-id's `STAMP` in the binary (`link::sibling_usable`).
    std::hint::black_box(acpmux::build_info::build());
    #[cfg(unix)]
    unsafe {
        let mut empty: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut empty);
        libc::pthread_sigmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());
    }
    acpmux::oom_rank::raise_agent();
    acpmux::qos::enter(acpmux::qos::Role::AgentHost);
    acpmux::agent_host::host::main()
}
