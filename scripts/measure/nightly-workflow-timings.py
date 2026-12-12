#!/usr/bin/env python3
"""Replay GitHub Actions timestamps for Nightly NEXT builds and Finish reels.

Save the workflows' run metadata as runs.json (a workflow_runs array) and save
each selected run's jobs as RUN_ID.jobs.json beside it. Use the same API for
both samples, keeping every jobs page and fixing the run attempt on reruns:

    cmux-gh gh api --paginate "repos/OWNER/REPO/actions/runs/$RUN/attempts/$ATTEMPT/jobs?per_page=100" \\
        | jq -s '{jobs: [.[].jobs[]]}' > "$RUN.jobs.json"

Replay the saved timestamps:
    python3 scripts/measure/nightly-workflow-timings.py runs.json --build 100 101 102 --finish 103 104 105

Select successful publications in both cohorts. For zero-clip Finish timing,
confirm the clip count in the selected runs' logs. A failed historical reel may
be included to measure time spent before it failed.
"""

from __future__ import annotations

import argparse
import json
import statistics
from datetime import datetime
from pathlib import Path


BUILD_JOBS = ('nightly-next-prebuild', 'nightly-next-build', 'nightly-next-one')


def seconds(start: str | None, end: str | None) -> float | None:
    if not start or not end:
        return None
    return (datetime.fromisoformat(end.replace('Z', '+00:00')) -
            datetime.fromisoformat(start.replace('Z', '+00:00'))).total_seconds()


def jobs(lab, run):
    return {job['name']: job for job in json.loads((lab / f'{run}.jobs.json').read_text())['jobs']}


def require_success(job):
    if job['conclusion'] != 'success':
        raise SystemExit(f"{job['html_url']} concluded {job['conclusion']}")


def step_wall(job, names):
    matching = [step for step in job['steps']
                if step['name'] in names and step['conclusion'] in {'success', 'failure'}]
    if not matching:
        return None
    return seconds(matching[0]['started_at'], matching[-1]['completed_at'])


def report(title, labels, rows):
    print(f'\n{title} (seconds)')
    print('\t'.join(['Run', *labels]))
    for run, values in rows:
        print('\t'.join([run, *('—' if value is None else f'{value:g}' for value in values)]))
    if rows:
        medians = []
        for column in zip(*(values for _, values in rows)):
            measured = [value for value in column if value is not None]
            medians.append(f'{statistics.median(measured):g}' if measured else '—')
        print('\t'.join(['Median', *medians]))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('metadata', type=Path)
    parser.add_argument('--build', nargs='+', default=[])
    parser.add_argument('--finish', nargs='+', default=[])
    parser.add_argument('--timeline', action='store_true', help='print timestamps for the measured jobs and their steps')
    args = parser.parse_args()
    if not args.build and not args.finish:
        parser.error('select runs with --build or --finish')
    lab = args.metadata.parent
    runs = {str(run['id']): run for run in json.loads(args.metadata.read_text())['workflow_runs']}
    build_rows = []
    for run in args.build:
        entries = jobs(lab, run)
        signer, publish = (entries[key] for key in ('nightly-next-one', 'publish-nightly-next-github'))
        require_success(signer)
        require_success(publish)
        build = min(
            (entries[name] for name in BUILD_JOBS
             if name in entries and entries[name]['conclusion'] in {'success', 'failure'}),
            key=lambda job: job['created_at'],
        )
        if args.timeline:
            for name in ('runner-preflight', 'decide', 'resolve-nightly-cmux-tui-client',
                         'admit-nightly-next-source', 'pick-nightly-next-signer', *BUILD_JOBS,
                         'published-build', 'publish-nightly-next-github'):
                if name in entries:
                    timeline(run, entries[name])
        build_rows.append((run, [
            seconds(runs[run]['run_started_at'], build['created_at']),
            seconds(build['created_at'], build['started_at']),
            seconds(runs[run]['run_started_at'], signer['created_at']),
            seconds(signer['created_at'], signer['started_at']),
            step_wall(signer, {'Set up runner'}),
            seconds(signer['completed_at'], publish['created_at']),
            seconds(publish['created_at'], publish['started_at']),
            seconds(publish['started_at'], publish['completed_at']),
            seconds(signer['completed_at'], publish['completed_at']),
            seconds(runs[run]['run_started_at'], publish['completed_at']),
        ]))
    report('Nightly NEXT', ['Start→Build queued', 'Build queue', 'Start→Signer queued', 'Signer queue',
                            'Signer setup', 'Signer end→Publish queued', 'Publish queue', 'Publish runtime',
                            'Signer end→Published', 'Start→Published'], build_rows)

    reel_rows = []
    for run in args.finish:
        reel = jobs(lab, run)['publish-nightly-reel']
        if reel['conclusion'] not in {'success', 'failure'}:
            raise SystemExit(f"{reel['html_url']} concluded {reel['conclusion']}")
        if args.timeline:
            timeline(run, reel)
        reel_rows.append((f"{run} ({reel['conclusion']})", [
            seconds(reel['created_at'], reel['completed_at']),
            seconds(reel['created_at'], reel['started_at']),
            step_wall(reel, {'Set up runner'}),
            step_wall(reel, {'Find the PRs with clips', 'Build and publish the reel'}),
        ]))
    report('Finish', ['Reel wall', 'Reel queue', 'Reel setup', 'Reel work'], reel_rows)


def timeline(run, job):
    print(f"{run}\t{job['id']}\t{job['name']}\t{job['created_at']}\t{job['started_at']}\t"
          f"{job['completed_at']}\t{job['conclusion']}")
    for step in job['steps']:
        print(f"\t{step['name']}\t{step['started_at']}\t{step['completed_at']}\t{step['conclusion']}")


if __name__ == '__main__':
    main()
