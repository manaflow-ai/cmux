# The host master a daemon's peer stream rides (src/peer_ssh_channel.rs), for a test's fake ssh.
# Its login (ssh -f -N) touches the ControlPath; ssh -O forward -L SOCK:127.0.0.1:PORT binds a
# detached forwarder at SOCK to resolve(PORT), an (addr, delay) (None: refuse, so the daemon falls
# back to -W), alive as long as that path. stand_in_master(args, resolve) exits for those two and
# returns for every other call; relay and splice come with it. Shared by every acpmux test fake
# ssh (include_str!), so a fake that handles -W alone cannot drift from the daemon's master path.
import os, pathlib, sys
def relay(read, write, close, delay):
    # Each chunk is held `delay` seconds, as a link of that one-way latency holds it.
    import queue, threading, time
    held = queue.Queue()
    def deliver():
        while True:
            item = held.get()
            if item is None:
                close()
                return
            wait = item[0] - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            write(item[1])
    out = threading.Thread(target=deliver, daemon=True)
    out.start()
    while True:
        try:
            data = read()
        except OSError:
            data = b''
        if not data:
            held.put(None)
            out.join()
            return
        held.put((time.monotonic() + delay, data))
def splice(addr, delay, rd, wr, close):
    # One stream to the peer's port: `rd`/`wr`/`close` are the near end (stdin and stdout for
    # `-W`, an accepted connection for a master's forward).
    import socket as net, threading
    peer = net.create_connection(addr)
    peer.setsockopt(net.IPPROTO_TCP, net.TCP_NODELAY, 1)
    threading.Thread(
        target=relay,
        args=(rd, peer.sendall, lambda: peer.shutdown(net.SHUT_WR), delay),
        daemon=True).start()
    relay(lambda: peer.recv(65536), wr, close, delay)
def stand_in_master(args, resolve):
    master = args[args.index('-S') + 1].replace('%%', '%') if '-S' in args else None
    if '-f' in args and '-N' in args and master:
        # The host's master login (`peer_ssh_channel.rs` `login_argv`): there is no real master, so
        # its ControlPath stands for one: what a daemon checks before it asks for a forward.
        pathlib.Path(master).touch()
        sys.exit(0)
    if '-O' in args and args[args.index('-O') + 1] == 'forward' and master:
        # A stream over the master (`forward_argv`): listen at the unix socket `-L` names and
        # forward each connection to the peer's port, as a master does, for as long as the
        # stand-in master's path lives (the test's home).
        import socket as net, threading, time
        local = args[args.index('-L') + 1].split(':', 1)[0]
        found = resolve(int(args[args.index('-L') + 1].rsplit(':', 1)[1]))
        if not found:
            sys.exit(1)
        addr, delay = found
        if os.fork():
            deadline = time.monotonic() + 10
            while not os.path.exists(local) and time.monotonic() < deadline:
                time.sleep(0.02)
            sys.exit(0 if os.path.exists(local) else 1)
        os.setsid()
        if os.fork():
            os._exit(0)
        listener = net.socket(net.AF_UNIX, net.SOCK_STREAM)
        listener.bind(local)
        listener.listen(64)
        listener.settimeout(1)
        def serve(conn):
            def write_out(data):
                conn.sendall(data)
            try:
                splice(addr, delay, lambda: conn.recv(65536), write_out,
                       lambda: conn.shutdown(net.SHUT_WR))
            except OSError:
                pass
            conn.close()
        while os.path.exists(master):
            try:
                conn, _ = listener.accept()
            except OSError:
                continue
            threading.Thread(target=serve, args=(conn,), daemon=True).start()
        os._exit(0)
