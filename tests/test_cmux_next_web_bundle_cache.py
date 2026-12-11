#!/usr/bin/env python3
"""Keep the cmux-next web-bundle cache usable across Linux and macOS jobs."""

from __future__ import annotations

from pathlib import Path
import sys
import re


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
SIZE_WORKFLOW = ROOT / ".github/workflows/cmux-next-size-budget.yml"
WEB_CACHE_KEY = "cmux-next-web-bundles-v1-${{ steps.web-bundle-key.outputs.key }}"
CONSUMERS = ("swift-test", "daemon-test", "generated-files")


def expand_step_aliases(workflow: str) -> str:
    """The workflow text with each YAML step alias (`      - *x`) written out as its anchored step and each anchored
    step (`      - &x` then `        name: ...`) as a plain `      - name: ...`: cmux#80417 writes a repeated step once
    in cmux-next.yml, and these checks read step text."""
    lines = workflow.split("\n")
    steps: dict[str, list[str]] = {}
    for i, line in enumerate(lines):
        m = re.fullmatch(r"(\s*)- &([A-Za-z0-9_.-]+)\s*", line)
        if not m:
            continue
        indent = len(m.group(1))
        body = []
        for nxt in lines[i + 1:]:
            if nxt.strip() and len(nxt) - len(nxt.lstrip(" ")) <= indent:
                break
            body.append(nxt)
        while body and not body[-1].strip():
            body.pop()
        steps[m.group(2)] = [(indent, body)]
    out: list[str] = []
    for line in lines:
        anchor = re.fullmatch(r"(\s*)- &([A-Za-z0-9_.-]+)\s*", line)
        alias = re.fullmatch(r"(\s*)- \*([A-Za-z0-9_.-]+)\s*", line)
        if anchor:
            out.append(None)  # the next line, the step's first key, takes the dash
            continue
        if alias and alias.group(2) in steps:
            (indent, body), = steps[alias.group(2)]
            shift = len(alias.group(1)) - indent
            moved = [(" " * shift + b) if shift >= 0 else b[-shift:] for b in body]
            out.append(alias.group(1) + "- " + moved[0].lstrip(" "))
            out.extend(moved[1:])
            continue
        if out and out[-1] is None:
            out[-1] = line[:len(line) - len(line.lstrip(" ")) - 2] + "- " + line.lstrip(" ")
            continue
        out.append(line)
    return "\n".join(out)


def job_block(workflow: str, name: str) -> str:
    match = re.search(rf"^  {re.escape(name)}:\n(?P<body>(?:^(?!  [a-z0-9_-]+:\n).*(?:\n|$))*)", workflow, re.MULTILINE)
    assert match, f"missing job {name}"
    return match.group("body")


def step_block(job: str, name: str) -> str:
    marker = f"      - name: {name}\n"
    start = job.find(marker)
    if start < 0:
        # A name that ends in its compile cache state (#76621): "... app (${{ ... }} compile cache)".
        marker = f"      - name: {name} ("
        start = job.find(marker)
    assert start >= 0, f"missing step {name!r}"
    end = job.find("\n      - name: ", start + len(marker))
    return job[start : len(job) if end < 0 else end]


def cache_value(step: str, field: str) -> str:
    match = re.search(rf"^          {re.escape(field)}: (.+)$", step, re.MULTILINE)
    assert match, f"missing cache field {field}"
    return match.group(1)


def step_if(step: str) -> str:
    match = re.search(r"^        if: (.+)$", step, re.MULTILINE)
    assert match, "missing step condition"
    return match.group(1)


def builder_count(event: str, producer_result: str, *, r2_hit: bool = False,
                  cache_hit: bool = False, artifact_success: bool = False,
                  reuse_hit: bool = False) -> int:
    """Model the PR duplicate-build guard, including the non-PR fallback."""
    if reuse_hit or r2_hit or cache_hit or artifact_success:
        return 0
    if event == "pull_request" and producer_result == "success":
        return 0  # the consumer fails closed instead of compiling again
    return int(event != "pull_request" or producer_result == "skipped")


def old_builder_count(*, r2_hit: bool = False, cache_hit: bool = False,
                      artifact_success: bool = False, reuse_hit: bool = False) -> int:
    """The pre-fix predicate, retained to make the modeled delta explicit."""
    return int(not (r2_hit or cache_hit or artifact_success) and not reuse_hit)


def check_delivery_builder_counts() -> None:
    cases = (
        ("pr-failed-download", "pull_request", "success", {}, 1, 0),
        ("pr-valid-artifact", "pull_request", "success", {"artifact_success": True}, 0, 0),
        ("pr-skipped-producer", "pull_request", "skipped", {}, 1, 1),
        ("push-failed-download-fallback", "push", "success", {}, 1, 1),
    )
    for name, event, producer, kwargs, before, after in cases:
        assert old_builder_count(**kwargs) == before, name
        assert builder_count(event, producer, **kwargs) == after, name


def main() -> None:
    workflow = expand_step_aliases(WORKFLOW.read_text(encoding="utf-8"))

    producer = job_block(workflow, "web-bundles")
    for name in ("Look up the cached web bundles", "Cache the web bundles under this source key"):
        step = step_block(producer, name)
        assert cache_value(step, "key") == WEB_CACHE_KEY
        assert cache_value(step, "enableCrossOsArchive") == "true"

    # Consumers read R2 first (feat-cmux-next's published bundles, #22576),
    # then this run's GitHub cache entry, and build only when both miss. Bun
    # and Node are set up on every path, before the bundles are installed.
    r2_hit = "steps.web-bundle-r2.outputs.cache-hit == 'true'"
    r2_miss = "steps.web-bundle-r2.outputs.cache-hit != 'true'"
    gh_hit = "steps.web-bundle-cache.outputs.cache-hit == 'true'"
    gh_miss = "steps.web-bundle-cache.outputs.cache-hit != 'true'"
    for job_name in CONSUMERS:
        job = job_block(workflow, job_name)
        source_key = step_block(job, "Source key of the web bundles")
        r2 = step_block(job, "Restore the web bundles from R2")
        restore = step_block(job, "Restore the web bundles built for this source key")
        artifact = step_block(job, "Download the web bundles this run's bundle job built")
        fail_delivery = step_block(job, "Fail when the built web bundles could not be delivered")
        install = step_block(job, "Install the restored web bundles")
        build = step_block(job, "Build the web bundles")
        setup_node = step_block(job, "Setup Node")

        assert cache_value(r2, "key") == WEB_CACHE_KEY, job_name
        assert cache_value(restore, "key") == WEB_CACHE_KEY, job_name
        assert cache_value(restore, "enableCrossOsArchive") == "true", job_name
        # A job may add its own guard (swift-test skips all of it on a reused result).
        assert r2_miss in step_if(restore), job_name
        assert f"{r2_hit} || {gh_hit}" in step_if(install), job_name
        assert f"{r2_miss} && {gh_miss}" in step_if(build), job_name
        assert "github.event_name != 'pull_request' || needs.web-bundles.result == 'skipped'" in step_if(build), job_name
        assert "github.event_name == 'pull_request'" in step_if(fail_delivery), job_name
        assert "steps.web-bundle-artifact.outcome != 'success'" in step_if(fail_delivery), job_name
        assert "refusing a duplicate local build" in fail_delivery, job_name
        assert "continue-on-error: true" in artifact, job_name

        order = [job.index(step) for step in (setup_node, source_key, r2, restore, artifact, fail_delivery, install, build)]
        assert order == sorted(order), f"{job_name}: web-bundle steps out of order"

    check_delivery_builder_counts()
    check_dev_release_compile(workflow)
    check_size_budget_head_cache()
    print("cmux-next web-bundle cache workflow contract passed")


def check_size_budget_head_cache() -> None:
    """The size-budget head measurement reuses the producer's exact source key."""
    workflow = SIZE_WORKFLOW.read_text(encoding="utf-8")
    job = job_block(workflow, "web-head")
    source_key = step_block(job, "Source key of the web bundles")
    r2 = step_block(job, "Restore the published web bundles")
    cache = step_block(job, "Restore the web bundles from the source-keyed cache")
    setup_bun = step_block(job, "Setup Bun")
    setup_node = step_block(job, "Setup Node")
    measure = step_block(job, "Build and measure")

    assert "web-bundle-key.py . --source" in source_key
    assert cache_value(r2, "key") == WEB_CACHE_KEY
    assert cache_value(cache, "key") == WEB_CACHE_KEY
    assert cache_value(cache, "enableCrossOsArchive") == "true"
    assert "steps.web-bundle-r2.outputs.cache-hit != 'true'" in step_if(cache)
    miss = "steps.web-bundle-r2.outputs.cache-hit != 'true' && steps.web-bundle-cache.outputs.cache-hit != 'true'"
    assert miss in step_if(setup_bun)
    assert miss in step_if(setup_node)
    assert 'WEB_BUNDLE_HIT' in measure
    assert 'if [[ "$WEB_BUNDLE_HIT" != true ]]; then' in measure
    order = [job.index(step) for step in (source_key, r2, cache, setup_bun, setup_node, measure)]
    assert order == sorted(order), "web-head cache steps out of order"


def check_dev_release_compile(workflow: str) -> None:
    """The DEV Release compile installs the Linux-built bundles and builds on its Mac only without them.

    Leo, 2026-10-26: "just give them the cache. we have done this before with classic. we have
    so many 32vcpu linux blacksmith machines". The web-bundles job runs on DEV daily runs too
    (it was skipped there), at the commit the compile builds, so a DEV commit whose sources no
    push stored still gets its bundles from Linux. On the Mac, node is set up only for the
    fallback build (bun always: it compiles the Cloud bridge), and a refused install (incomplete tree, stale inspector page) builds.
    """
    producer = job_block(workflow, "web-bundles")
    producer_if = re.search(r"^    if: (.+)$", producer, re.MULTILINE).group(1)
    assert "inputs.dev_daily != true && inputs.same_tree_sha == ''" not in producer_if, \
        "web-bundles must not be skipped on DEV daily runs"
    assert "(inputs.dev_daily == true || inputs.same_tree_sha == '')" in producer_if
    assert "ref: ${{ inputs.same_tree_sha || '' }}" in producer, \
        "web-bundles must build the commit a same-tree DEV run compiles"
    assert "runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'" in producer
    # It takes the one Linux label (scripts/ci/one_linux_label.py), no size.
    assert "|| 'cmux-linux' }}" in producer
    assert not re.search(r"blacksmith-\d+vcpu-ubuntu-2404(?!-)|RUNNER_POOLS\)\.linux_\d", producer)
    assert "needs.path_route.outputs.scheme" not in producer_if, \
        "scheme-only routing must not create an extra web producer"

    job = job_block(workflow, "cmux-scheme-compile")
    assert "web-bundles" in job_block(workflow, "cmux-scheme-compile")
    source_key = step_block(job, "Source key of the web bundles")
    r2 = step_block(job, "Restore the web bundles from R2")
    restore = step_block(job, "Restore the web bundles built for this source key")
    artifact = step_block(job, "Download the web bundles this run's bundle job built")
    fail_delivery = step_block(job, "Fail when the built web bundles could not be delivered")
    install = step_block(job, "Install the restored web bundles")
    fail_install = step_block(job, "Fail when restored web bundles could not be installed")
    setup_bun = step_block(job, "Setup Bun")
    setup_node = step_block(job, "Setup Node")
    build = step_block(job, "Build the web bundles")
    compile_step = step_block(job, "Compile the cmux NEXT DEV Release app")

    assert cache_value(r2, "key") == WEB_CACHE_KEY
    assert cache_value(restore, "key") == WEB_CACHE_KEY
    assert cache_value(restore, "enableCrossOsArchive") == "true"
    assert "rm -rf web-bundles-out" in source_key, "a reused mini workspace must not install an old tree"
    assert "build-web-bundles.sh --from web-bundles-out" in install
    assert "steps.web-bundle-artifact.outcome == 'success'" in step_if(install)
    assert "github.event_name == 'pull_request'" in step_if(fail_delivery)
    assert "steps.web-bundles-from.outcome != 'success'" in step_if(fail_install)
    assert "steps.fleet-app.outputs.ok != 'true'" in step_if(fail_install)
    assert "continue-on-error: true" in artifact
    for step in (r2, restore, install):
        assert "continue-on-error: true" in step, "a restore problem must fall back to the Mac build"
    fallback = "steps.web-bundles-from.outcome != 'success'"
    for step in (setup_node, build):
        assert fallback in step_if(step), "node and the build run only when no tree was installed"
        assert "steps.dev-product.outputs.hit != 'true'" in step_if(step)
    # Bun sets up even over an installed tree: build-cloud-v2-bridge.sh compiles the app's Cloud bridge with it (#77649).
    assert fallback not in step_if(setup_bun), "a restored tree must not skip bun: the DEV app would ship no Cloud"
    assert "steps.dev-product.outputs.hit != 'true'" in step_if(setup_bun)
    assert "github.event_name != 'pull_request' || needs.web-bundles.result == 'skipped'" in step_if(build)
    assert "--from" not in build and "--out-root" not in build

    order = [job.index(step) for step in (source_key, r2, restore, install, setup_bun, setup_node, build, compile_step)]
    assert order == sorted(order), "DEV Release compile web-bundle steps out of order"


if __name__ == "__main__":
    main()
