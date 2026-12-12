#!/usr/bin/env python3
"""Compare two checkout launchers against the same local Git archive.

Run on a reserved measurement host, with the Git fixture and adapter already
available on that host. Hold the host's benchmark lock for the whole command.

  cmux-ci run --ref SHA --timeout 1200 --not-tests -- nice -n 19 \
    python3 scripts/measure/checkout-startup.py --repo GIT_DIR --commit FIXTURE_SHA \
    --adapter ADAPTER --before BASELINE_LAUNCHER --after CANDIDATE_LAUNCHER

The executable adapter receives GIT_DIR COMMIT ARCHIVE LAUNCHER CACHE SESSION.
It writes a JSON object of numeric phase measurements, including total wall
seconds, to stdout. Give it a fresh session for each run and a persistent cache
per arm. The candidate runs once to prime its cache, followed by interleaved
samples. The archive is local, so the timings exclude network transfer.
"""

import argparse
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import tempfile


def emit(**record):
    print(json.dumps(record, sort_keys=True), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--repo', required=True, type=Path)
    parser.add_argument('--commit', default='HEAD')
    parser.add_argument('--adapter', required=True, type=Path)
    parser.add_argument('--before', required=True, type=Path)
    parser.add_argument('--after', required=True, type=Path)
    parser.add_argument('--runs', default=3, type=int, choices=range(3, 6))
    args = parser.parse_args()
    load = os.getloadavg()[0]
    emit(host=os.uname().nodename, load_1m=load)
    if load > 30:
        raise SystemExit('one-minute load exceeds 30')

    repo = args.repo.resolve()
    git = ['git', '-C', repo, '-c', 'pack.threads=4']
    env = {**os.environ, 'GIT_NO_LAZY_FETCH': '1', 'RAYON_NUM_THREADS': '4'}
    commit = subprocess.check_output([*git, 'rev-parse', '--verify', '--end-of-options',
                                      f'{args.commit}^{{commit}}'], text=True, env=env).strip()
    paths = subprocess.check_output([*git, 'ls-tree', '-rz', '--name-only', commit], env=env).count(b'\0')
    with tempfile.TemporaryDirectory(prefix='checkout-startup-') as scratch:
        root = Path(scratch)
        archive = root / 'fixture.tar'
        subprocess.run([*git, 'archive', '-o', archive, commit], check=True, env=env)
        archive_bytes = archive.stat().st_size
        if archive_bytes > 3 * (1 << 30):
            raise SystemExit('archive exceeds the 3 GiB fixture limit')
        emit(fixture_commit=commit, git_paths=paths, archive_bytes=archive_bytes)

        def measure(arm, sample):
            session = root / f'{arm}-{sample}'
            session.mkdir()
            launcher = getattr(args, arm).resolve()
            result = subprocess.check_output([args.adapter.resolve(), repo, commit, archive,
                                              launcher, root / arm, session], text=True, env=env)
            timings = json.loads(result)
            emit(arm=arm, sample=sample, timings=timings, load_1m=os.getloadavg()[0])
            shutil.rmtree(session)
            return timings

        measure('after', 'cold')
        samples = {'before': [], 'after': []}
        for index in range(args.runs):
            order = ('before', 'after') if index % 2 == 0 else ('after', 'before')
            for arm in order:
                samples[arm].append(measure(arm, index + 1))
        phases = {phase for readings in samples.values() for sample in readings for phase in sample}
        medians = {arm: {phase: statistics.median(sample.get(phase, 0) for sample in readings)
                         for phase in phases} for arm, readings in samples.items()}
        emit(medians=medians, load_1m=os.getloadavg()[0])


if __name__ == '__main__':
    main()
