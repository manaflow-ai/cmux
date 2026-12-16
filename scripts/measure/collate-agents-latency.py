#!/usr/bin/env python3
"""scripts/measure/collate-agents.py with its remote 75 ms away: a userspace delaying proxy, no root, no netem.

    python3 scripts/measure/collate-agents-latency.py --selftest
    python3 scripts/measure/collate-agents-latency.py --acpmux PATH [collate-agents.py's own flags]
    Fleet: `cmux-ci test --setup rust -- 'set -o pipefail; python3 scripts/measure/collate-agents-latency.py
    --selftest && (cd cmux-tui && cargo build --release -p acpmux) && python3 scripts/measure/collate-agents-latency.py
    --acpmux TARGET_DIR/release/acpmux'` (TARGET_DIR: `cargo metadata`'s target_directory).

collate-agents.py's remote is a local path, so its fetches cost no network time and ten agents' calls barely
overlap. Here `git daemon` serves it on 127.0.0.1 behind a proxy that delivers every chunk RTT_MS/2 after it was
read, in each direction, at most BW_MBIT megabits per second per direction (env, default 75 ms and 100 Mbit/s).
Every fetch and ls-remote crosses it; remote reads are counted from the daemon's own upload-pack requests. The
bench's passes run unchanged. It needs no sudo: fleet pool workers may run jobs with no_new_privileges, where
netns and tc fail (cmux#77844, 2026-12-09). --selftest checks the daemon, the proxy's RTT and the count in about
a second, before a build is spent.
"""
import collections, importlib.util, os, socket, subprocess, sys, tempfile, threading, time
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

RTT_MS = float(os.environ.get("RTT_MS", "75"))
BW_MBIT = float(os.environ.get("BW_MBIT", "100"))
ONE_WAY = RTT_MS / 2000.0
BYTES_PER_S = BW_MBIT * 1e6 / 8


def pump(src, dst):
    """Read from src; deliver each chunk to dst ONE_WAY after it arrived, paced to BYTES_PER_S."""
    q, cv, done = collections.deque(), threading.Condition(), [False]

    def reader():
        try:
            while True:
                b = src.recv(65536)
                if not b:
                    break
                with cv:
                    q.append((time.monotonic() + ONE_WAY, b))
                    cv.notify()
        except OSError:
            pass
        with cv:
            done[0] = True
            cv.notify()

    threading.Thread(target=reader, daemon=True).start()
    free_at = 0.0
    try:
        while True:
            with cv:
                while not q and not done[0]:
                    cv.wait()
                if not q:
                    break
                due, b = q.popleft()
            now = time.monotonic()
            start = max(due, free_at)
            if start > now:
                time.sleep(start - now)
            dst.sendall(b)
            free_at = max(start, time.monotonic()) + len(b) / BYTES_PER_S
    except OSError:
        pass
    for s in (dst,):
        try:
            s.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def proxy(listen_port, target_port):
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("127.0.0.1", listen_port))
    ls.listen(256)

    def serve():
        while True:
            c, _ = ls.accept()
            u = socket.create_connection(("127.0.0.1", target_port))
            for s in (c, u):
                s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            threading.Thread(target=pump, args=(c, u), daemon=True).start()
            threading.Thread(target=pump, args=(u, c), daemon=True).start()

    threading.Thread(target=serve, daemon=True).start()


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


daemons = []


def serve_repo_root(log):
    """git daemon for every repo under / on a free port, behind the delaying proxy: the proxy's port."""
    dport, pport = free_port(), free_port()
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    d = subprocess.Popen(["git", "-c", "safe.directory=*", "daemon", "--export-all", "--base-path=/",
                          "--reuseaddr", "--verbose", "--listen=127.0.0.1", "--port=%d" % dport,
                          "--log-destination=stderr", "/"],
                         stderr=open(log, "w"), stdout=subprocess.DEVNULL, env=env)
    daemons.append(d)
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", dport), timeout=1).close()
            break
        except OSError:
            if d.poll() is not None:
                sys.exit("latency-driver: git daemon exited %s: %s" % (d.returncode, open(log).read()[-400:]))
            time.sleep(0.1)
    else:
        sys.exit("latency-driver: git daemon did not listen")
    proxy(pport, dport)
    return pport


def upload_packs(log):
    with open(log) as f:
        return sum(1 for l in f if "Request upload-pack" in l)


def selftest():
    """Seconds, not a build: git daemon runs, the proxy adds its RTT, and a clone crosses it."""
    t0 = time.time()
    d = tempfile.mkdtemp(prefix="latency-selftest-")
    env = dict(os.environ, GIT_AUTHOR_NAME="b", GIT_AUTHOR_EMAIL="b@b", GIT_COMMITTER_NAME="b",
               GIT_COMMITTER_EMAIL="b@b", GIT_CONFIG_NOSYSTEM="1")
    for k in [k for k in env if k.startswith("GIT_") and k not in (
            "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_CONFIG_NOSYSTEM")]:
        del env[k]
    seed = os.path.join(d, "seed")
    subprocess.run(["git", "init", "-q", "-b", "main", seed], check=True, env=env)
    open(os.path.join(seed, "f"), "w").write("x\n")
    subprocess.run(["git", "add", "f"], cwd=seed, check=True, env=env)
    subprocess.run(["git", "commit", "-qm", "c"], cwd=seed, check=True, env=env)
    bare = os.path.join(d, "r.git")
    subprocess.run(["git", "clone", "-q", "--bare", seed, bare], check=True, env=env)
    log = os.path.join(d, "daemon.log")
    port = serve_repo_root(log)
    url = "git://127.0.0.1:%d%s" % (port, bare)
    times = []
    for _ in range(3):
        s = time.monotonic()
        p = subprocess.run(["git", "ls-remote", url], capture_output=True, text=True, env=env)
        times.append((time.monotonic() - s) * 1000)
        if p.returncode != 0:
            sys.exit("latency-driver selftest: ls-remote over the proxy failed: " + p.stderr[-300:])
    subprocess.run(["git", "clone", "-q", url, os.path.join(d, "c")], check=True, env=env)
    n = upload_packs(log)
    best = min(times)
    print("latency-driver selftest: ls-remote over the proxy %s ms (RTT %g ms, %g Mbit/s); daemon counted %d "
          "upload-packs; %.1f s" % ([round(t) for t in times], RTT_MS, BW_MBIT, n, time.time() - t0), flush=True)
    if best < RTT_MS or n != 4:
        sys.exit("latency-driver selftest: expected >= %g ms per ls-remote and 4 upload-packs" % RTT_MS)


def bench(bench_path, argv):
    spec = importlib.util.spec_from_file_location("collate_agents", bench_path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    urls, logs, base = {}, {}, {}
    orig_make_remote, orig_sh, orig_lines = m.make_remote, m.sh, m.lines

    def make_remote(root_dir, commits):
        seed, remote, counter, wrapper = orig_make_remote(root_dir, commits)
        log = os.path.join(root_dir, "daemon.log")
        port = serve_repo_root(log)
        urls[remote] = "git://127.0.0.1:%d%s" % (port, remote)
        logs[counter] = log
        return seed, remote, counter, wrapper

    def sh(*args, **kw):
        # Over git:// the client names the service; a custom uploadpack path is refused by the daemon, so
        # the clone keeps git-upload-pack and the daemon's log counts the reads.
        if args[:3] == ("git", "config", "remote.origin.uploadpack"):
            return subprocess.CompletedProcess(args, 0, "", "")
        if args[:3] == ("git", "clone", "-q") and args[3] in urls:
            args = args[:3] + (urls[args[3]],) + args[4:]
        return orig_sh(*args, **kw)

    def lines(path):
        if path in logs:
            return upload_packs(logs[path]) - base.get(path, 0)
        return orig_lines(path)

    def tracking_open(path, mode="r", *a, **kw):
        # The bench truncates its counter right before the rounds: start the daemon count there too.
        if mode == "w" and path in logs:
            base[path] = upload_packs(logs[path])
        return open(path, mode, *a, **kw)

    m.open = tracking_open
    m.make_remote, m.sh, m.lines = make_remote, sh, lines
    safe_print("latency-driver: remote behind a %g ms RTT, %g Mbit/s proxy" % (RTT_MS, BW_MBIT), file=sys.stderr,
               flush=True)
    sys.argv = [bench_path, *argv]
    try:
        m.main()
    finally:
        for d in daemons:
            d.terminate()


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--selftest"]:
            selftest()
        else:
            here = os.path.dirname(os.path.abspath(__file__))
            bench(os.path.join(here, "collate-agents.py"), sys.argv[1:])
    finally:
        for d in daemons:
            d.terminate()
