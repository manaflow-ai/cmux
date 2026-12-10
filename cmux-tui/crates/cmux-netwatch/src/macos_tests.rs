//! The macOS watch wakes for a change of network only (daemon_idle on the fleet, 2026-11-29:
//! `cmux-network-watch` ran in all 6 idle windows). It read the routing socket, and the routing
//! socket hands every listener each route message of the machine: a lookup that finds no route
//! (`RTM_MISS`, 1.4 a second on an idle Mac) and any process's route query (`RTM_GET`, as
//! `route get` sends). Each one woke the thread for a read it then threw away.
use super::*;
use std::os::fd::FromRawFd;

/// A route query for 127.0.0.1 on a socket of its own, as `route -n get 127.0.0.1` sends it.
fn route_query() {
    #[repr(C)]
    struct Query {
        header: libc::rt_msghdr,
        dst: libc::sockaddr_in,
    }
    // SAFETY: plain socket(2); the fd is owned below.
    let fd = unsafe { libc::socket(libc::PF_ROUTE, libc::SOCK_RAW, libc::AF_UNSPEC) };
    assert!(fd >= 0, "a routing socket");
    // SAFETY: a fresh fd owned once.
    let sender = unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) };
    // SAFETY: both are plain C structs for which all zeroes is valid.
    let mut query: Query = unsafe { std::mem::zeroed() };
    query.header.rtm_msglen = size_of::<Query>() as u16;
    query.header.rtm_version = libc::RTM_VERSION as u8;
    query.header.rtm_type = 4; // RTM_GET
    query.header.rtm_addrs = 1; // RTA_DST
    query.header.rtm_seq = 1;
    query.dst.sin_len = size_of::<libc::sockaddr_in>() as u8;
    query.dst.sin_family = libc::AF_INET as u8;
    query.dst.sin_addr.s_addr = u32::from_be_bytes([127, 0, 0, 1]).to_be();
    use std::os::fd::AsRawFd;
    // SAFETY: `query` is valid for its size.
    let sent =
        unsafe { libc::write(sender.as_raw_fd(), (&raw const query).cast(), size_of::<Query>()) };
    assert_eq!(sent, size_of::<Query>() as isize, "the route query went out");
}

#[test]
fn a_route_query_does_not_wake_the_watch() {
    let socket = imp::open().expect("the watch's socket");
    let (_owner, ended) = owner_pipe().expect("a wake pipe");
    route_query();
    let mut buf = vec![0u8; 16 * 1024];
    let mut woke = 0;
    loop {
        match imp::read(&socket, &ended, &mut buf, Some(Duration::from_millis(500))) {
            // macOS opens no wake clock, so no Wake comes; one would count as a wake.
            Read::Message(_) | Read::Wake => woke += 1,
            Read::Quiet => break,
            Read::Ended | Read::Failed => panic!("the watch's socket failed"),
        }
    }
    assert_eq!(woke, 0, "a route query that changed no network woke the watch {woke} times");
}

/// A kernel network event the watch acts on, and ones it does not.
#[test]
fn only_address_and_link_events_are_a_change() {
    fn event(subclass: u32, code: u32) -> Vec<u8> {
        let mut m = Vec::new();
        for word in [28u32, 1, 1, subclass, 0, code, 0] {
            m.extend_from_slice(&word.to_ne_bytes());
        }
        m
    }
    assert!(imp::is_change(&event(1, 1)), "an IPv4 address added");
    assert!(imp::is_change(&event(1, 3)), "an IPv4 address removed");
    assert!(imp::is_change(&event(6, 5)), "an IPv6 address from a router advertisement");
    assert!(imp::is_change(&event(6, 3)), "an IPv6 address removed");
    assert!(imp::is_change(&event(2, 13)), "a link up");
    assert!(imp::is_change(&event(2, 12)), "a link down");
    assert!(imp::is_change(&event(2, 1)), "an interface's flags");
    assert!(!imp::is_change(&event(2, 20)), "a Wi-Fi link quality change");
    assert!(!imp::is_change(&event(2, 21)), "an AWDL peer seen");
    assert!(!imp::is_change(&event(1, 9)), "an ARP failure");
    assert!(imp::is_change(&[]), "an overflow counts");
}

/// The kernel hands the watch only the subclasses that can be a change (daemon_idle on the fleet,
/// 2026-11-29: with the whole network class, `cmux-network-watch` still ran in 4 of 6 idle windows,
/// each time for an IPv6 router advertisement, `KEV_ND6_SUBCLASS` code `KEV_ND6_RA`, that
/// [`is_change_event`] then threw away). A kernel filter takes one subclass, so the watch keeps one
/// socket for each.
#[test]
fn the_kernel_hands_the_watch_only_subclasses_that_can_change() {
    let subclasses = imp::subclasses();
    assert!(
        !subclasses.contains(&0),
        "subclass 0 is the whole network class: every event wakes the watch"
    );
    for subclass in 0..64 {
        if (0..64).any(|code| is_change_event(subclass, code)) {
            assert!(
                subclasses.contains(&subclass),
                "subclass {subclass} can be a change and is not watched"
            );
        } else {
            assert!(
                !subclasses.contains(&subclass),
                "subclass {subclass} is never a change and wakes the watch"
            );
        }
    }
    let socket = imp::open().expect("the watch's sockets");
    assert_eq!(socket.fds().len(), subclasses.len(), "one filtered socket for each subclass");
}
