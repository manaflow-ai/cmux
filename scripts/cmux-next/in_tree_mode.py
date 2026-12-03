"""In-tree Chromium pages for the harnesses (plans/cmux-next/in-tree-pages.md).

The app decides the mode once at launch: `CMUX_IN_TREE_PAGES` (1 or 0) first, then `browser.inTreePages` in the
build's debug-tunables.json (DEV and NIGHTLY only: Release and RC read no file), then off. A harness picks the mode with
`--in-tree on|off` (default `keep`: whatever the build decides, so off unless the file or the caller's environment turns
it on), which sets the environment variable for every launch it makes, its children's included
(bench_launch.BenchApp passes it on). After a launch it reads the mode back from `debug.cef` `in_tree` and refuses a
run whose app reports another mode, so an OFF-versus-IN comparison on one build is what it says.

    import in_tree_mode
    in_tree_mode.add_arguments(parser)
    opts = parser.parse_args()
    in_tree_mode.apply(opts.in_tree)            # before the first launch
    ...
    mode = in_tree_mode.read(rpc)                # after the app came up
    problem = in_tree_mode.mismatch(opts.in_tree, mode)
    if problem: sys.exit(problem)
"""
import os

ENV = "CMUX_IN_TREE_PAGES"
KEY = "browser.inTreePages"
CHOICES = ("keep", "on", "off")


def add_arguments(parser):
    parser.add_argument("--in-tree", dest="in_tree", choices=CHOICES, default="keep",
                        help="in-tree Chromium pages for every launch: on, off, or keep (the build's own decision)")


def apply(choice, env=None):
    """Sets the switch for this process's launches (and `env`, a launch environment a script builds itself)."""
    if choice == "keep":
        value = os.environ.get(ENV)
    else:
        value = "1" if choice == "on" else "0"
        os.environ[ENV] = value
    if env is not None and value is not None:
        env[ENV] = value
    return env


def read(rpc):
    """The app's mode, `debug.cef` `in_tree`: off, pending, on, `unsupported_fork: ...`, `unread: ...` (the socket
    answered an error or nothing, which `mismatch` refuses for on and off), or None (a build without the field)."""
    reply = rpc("debug.cef")
    if not isinstance(reply, dict) or not reply:
        return "unread: no reply"
    if "in_tree" not in reply and "error" in reply:  # a not-ok reply with no message is {"error": None}
        return f"unread: {str(reply['error'] or 'an error with no message')[:200]}"
    return reply.get("in_tree")


def from_reply(call):
    """`read`'s rpc for a client whose `call(method)` answers the socket's whole reply (`ok`, `result`, `error`): a
    refused call gives its error, so `read` names it in its `unread: ...`."""
    def rpc(method):
        reply = call(method)
        if not isinstance(reply, dict):
            return None
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    return rpc


def mismatch(choice, status):
    """Why a run asked for `choice` does not have it (None when it does, or when the harness kept the build's mode).
    An engine without the in-tree calls (`unsupported_fork: ...`: an engine before fork API 39, x86_64) keeps child-window
    pages, which is what `off` asks for."""
    if choice == "on" and status != "on":
        return f"asked for in-tree pages, the app reports in_tree={status!r}"
    if choice == "off" and status not in ("off", None) and not str(status).startswith("unsupported_fork"):
        return f"asked for in-tree pages off, the app reports in_tree={status!r}"
    return None


def record(choice, status):
    """The fields a harness's JSON keeps for its run."""
    return {"in_tree_requested": choice, "in_tree": status}
