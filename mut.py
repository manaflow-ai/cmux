import sys
A="cmux-tui/crates/acpmux/src/"
def r(p,a,b):
    t=open(A+p).read(); assert t.count(a)==1,(p,t.count(a)); open(A+p,"w").write(t.replace(a,b))
m=sys.argv[1]
if m=="owner": r("server/remote_guard/cancel_owner.rs",'''    origin == crate::server::Origin::Peer
        && auth.peer_daemon()
        && crate::hub::vm_boundary::owner(auth, super::control_of(origin, auth, params), params)
''','''    let _ = (origin, auth, params);
    true
''')
if m=="deny":
    r("hub/permissions.rs",'''PermissionPolicy::DenyAll => pick(&["reject_once", "reject_always"]),''','''PermissionPolicy::DenyAll => pick(&["allow_once", "allow_always"]),''')
    r("hub/permissions.rs",'''            let denied = policy == PermissionPolicy::DenyAll
                || rule ==''','''            let denied = rule ==''')
