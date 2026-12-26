#!/usr/bin/env python3
"""Throwaway measuring for the daemon tests on cmux-linux. Never merged."""
import json, os, re, subprocess, sys, time

G = 1 << 30
T = 'cmux-tui/target'
HASH = re.compile(r'-([0-9a-f]{16})(?=\.|$)')


def mem():
    rel = next((l.split(':', 2)[2].strip() for l in open('/proc/self/cgroup') if l.startswith('0:')), '/')
    p = '/sys/fs/cgroup' + rel.rstrip('/')
    low = peak = None
    while p.startswith('/sys/fs/cgroup'):
        try:
            v = open(p + '/memory.max').read().strip()
            if v.isdigit() and (low is None or int(v) < low):
                low = int(v)
        except OSError:
            pass
        try:
            peak = peak or int(open(p + '/memory.peak').read())
        except (OSError, ValueError):
            pass
        if p == '/sys/fs/cgroup':
            break
        p = os.path.dirname(p)
    av = {l.split(':')[0]: int(l.split()[1]) * 1024 for l in open('/proc/meminfo')}
    return low, av['MemAvailable'], av['MemTotal'], peak


def g(x):
    return 'none' if x is None else f'{x / G:.1f}'


def gate():
    end = time.time() + 180
    while True:
        low, av, tot, _ = mem()
        have = min(x for x in (low, av) if x is not None)
        print(f'proof gate: limit {g(low)} available {g(av)} total {g(tot)} GiB, cores {len(os.sched_getaffinity(0))}, need 40', flush=True)
        if have >= 40 * G:
            return print('proof gate: holds the job')
        if time.time() > end:
            print('::error::proof gate: the slot does not hold the job; stopped before the build')
            sys.exit(1)
        time.sleep(15)


def du(p):
    r = subprocess.run(['du', '-sk', p], capture_output=True, text=True).stdout.split()
    return int(r[0]) / 1048576 if r else 0


def shape(tag):
    print(f'proof shape {tag}: total {du(T):.1f} GiB')
    for prof in sorted(os.listdir(T)) if os.path.isdir(T) else []:
        d = f'{T}/{prof}'
        if not os.path.isdir(d):
            continue
        subs = {s: round(du(f'{d}/{s}'), 2) for s in ('deps', 'build', 'incremental', '.fingerprint', 'examples') if os.path.isdir(f'{d}/{s}')}
        c = {}
        if os.path.isdir(d + '/.fingerprint'):
            for n in os.listdir(d + '/.fingerprint'):
                c[n.rsplit('-', 1)[0]] = c.get(n.rsplit('-', 1)[0], 0) + 1
        top = sorted(c.items(), key=lambda x: -x[1])[:6]
        print(f'proof shape {tag}: {prof} {du(d):.1f} GiB {subs} units {sum(c.values())} most-kept {top}', flush=True)


def watch():
    t0 = time.time()
    while True:
        low, av, _, peak = mem()
        print(f'proof watch {int(time.time() - t0)}s: limit {g(low)} peak {g(peak)} available {g(av)}', flush=True)
        time.sleep(120)


def used(path):
    u, bad = set(), 0
    for l in open(path):
        if not l.startswith('{'):
            continue
        m = json.loads(l)
        r = m.get('reason')
        ps = [os.path.dirname(m.get('out_dir') or '')] if r == 'build-script-executed' else (m.get('filenames') or []) if r == 'compiler-artifact' else []
        f = {h[1] for p in ps for h in [HASH.search(os.path.basename(p)) or HASH.search(os.path.basename(os.path.dirname(p)))] if h}
        bad += bool(ps and not f)
        u |= f
    return u, bad


def after():
    low, _, _, peak = mem()
    print(f'proof after: limit {g(low)} peak {g(peak)} GiB')
    shape('tests')
    tmp = os.environ['RUNNER_TEMP']
    u, bad = used(tmp + '/zz-messages.json')
    d = T + '/fast-test'
    fp = {m[1] for n in os.listdir(d + '/.fingerprint') for m in [HASH.search(n)] if m}
    print(f'proof used: {len(u)} hashes, {bad} without one, {len(u - fp)} not in .fingerprint, {len(fp)} on disk, {len(fp - u)} unused')
    size = n = 0
    for sub in ('.fingerprint', 'build', 'deps'):
        for e in list(os.scandir(f'{d}/{sub}')):
            m = HASH.search(e.name)
            if m and m[1] not in u:
                size += du(e.path)
                subprocess.run(['rm', '-rf', '--', e.path])
                n += 1
    print(f'proof trim: {n} entries, {size:.1f} GiB of fast-test were not used by this build')
    shape('trimmed')
    env = json.load(open(tmp + '/zz-env.json'))
    a, cwd = env.pop('__args'), env.pop('__cwd')
    t = time.time()
    r = subprocess.run(a, cwd=cwd, env=env, capture_output=True, text=True)
    print(f'proof second build after the trim: exit {r.returncode}, {time.time() - t:.0f} s, {len(re.findall(r"^ *Compiling ", r.stderr, re.M))} crates compiled')
    print(r.stderr[-600:])
    t = time.time()
    r = subprocess.run(f'tar -C {d} -cf - . | zstd -T8 -3 | wc -c', shell=True, capture_output=True, text=True)
    print(f'proof packed: {int(r.stdout or 0) / G:.2f} GiB in {time.time() - t:.0f} s {r.stderr[-200:]}')


def cargo(real, args):
    if args[:3] != ['test', '--profile', 'fast-test']:
        os.execv(real, [real] + args)
    a = [real, 'test', '--no-run', '--message-format=json-render-diagnostics'] + args[1:]
    tmp = os.environ['RUNNER_TEMP']
    json.dump({**os.environ, '__args': a, '__cwd': os.getcwd()}, open(tmp + '/zz-env.json', 'w'))
    t, n = time.time(), 0
    p = subprocess.Popen(a, stdout=open(tmp + '/zz-messages.json', 'w'), stderr=subprocess.PIPE, text=True)
    for l in p.stderr:
        n += l.lstrip().startswith('Compiling ')
        sys.stderr.write(l)
    s = p.wait()
    print(f'proof build: exit {s}, {time.time() - t:.0f} s, {n} crates compiled', flush=True)
    if s:
        sys.exit(s)
    os.execv(real, [real] + args)


c = sys.argv[1]
if c == 'cargo':
    cargo(sys.argv[2], sys.argv[3:])
elif c == 'shape':
    shape(sys.argv[2])
else:
    {'gate': gate, 'watch': watch, 'after': after}[c]()
