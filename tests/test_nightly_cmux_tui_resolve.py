#!/usr/bin/env python3
"""The nightly bundles the newest PUBLISHED cmux-tui tree and never waits for the tip's.

Regression: nightly-next run 37464320457 failed in resolve-nightly-cmux-tui-client
("cmux-tui for this checkout's tree 23f87460a409 is not published after 45 min").
cmux-tui-artifacts.yml lets a running build finish and a newer push replaces only
the pending run, so under steady pushes the tip's own tree may never publish.
The resolver walks back a bounded window of commits (pin-cmux-tui.sh
resolve-newest-published, behavior-tested by
scripts/cmux-next/tests/pin-cmux-tui-resolve-newest.test.sh, which this guard
also runs) and records the tree and commit it used.
"""

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import expand as nightly_expand  # noqa: E402  (moved step scripts back inline)
import test_ci_standalone_files as standalone_files  # noqa: E402  (by name: the sparse-list generator's import closure)

import re
import yaml

ROOT = Path(__file__).resolve().parents[1]
failures: list[str] = []


def check(condition: bool, message: str) -> None:
    if not condition:
        failures.append(message)


def sparse_beyond_closure(paths: set, expected_paths: set) -> set:
    """A tooling checkout's sparse paths less the files tests/test_ci_standalone_files.py --fix writes into the list:
    what a script in the list reaches by import or `source` (its static_refs). Any other extra stays, a scripts/ file
    nothing in the list imports as much as a build-tree path."""
    listed = [path.lstrip("/") for path in paths if path.lstrip("/").endswith(standalone_files.RUN_SUFFIXES)]
    reached = {dep for script in listed for dep in standalone_files.static_refs(script, ROOT)}
    return paths - {path for path in paths - expected_paths if path.lstrip("/") in reached}


def run_checks() -> None:
    """The checks, run when the file runs, never at import (tests/test_script_module_loads.py imports every
    sharing test file in each order: at import these took most of that test's time, 2026-12-12)."""
    text = nightly_expand((ROOT / ".github/workflows/nightly.yml").read_text())


    def expand_step_aliases(source: str) -> str:
        """Inline `- *name` step aliases with their `- &name` anchor's step, so a job that reuses
        an anchored step (publish-nightly's publication tooling checkout) is read as written out."""
        anchors = {m.group(2): (m.group(1), m.group(3)) for m in
                   re.finditer(r"^( *)- &([A-Za-z0-9_-]+)\n((?:\1  .*\n|\n(?=\1  ))+)", source, re.MULTILINE)}

        def inline(m: re.Match) -> str:
            indent, name = m.group(1), m.group(2)
            if name not in anchors or anchors[name][0] != indent:
                return m.group(0)
            body = anchors[name][1]
            return f"{indent}- " + body[len(indent) + 2:]
        return re.sub(r"^( *)- \*([A-Za-z0-9_-]+)\n", inline, source, flags=re.MULTILINE)


    text = expand_step_aliases(text)


    def expand_uses_aliases(source: str) -> str:
        """Inline `uses: *name` with its `uses: &name action@sha` anchor, so a step that reuses the anchored
        checkout action (nightly.yml's `*a-checkout`) is read as an actions/checkout step."""
        anchors = dict(re.findall(r"^\s+(?:- )?uses: &([A-Za-z0-9_-]+) (\S+)", source, re.MULTILINE))
        return re.sub(r"^(\s+(?:- )?uses: )\*([A-Za-z0-9_-]+)\s*$",
                      lambda m: m.group(1) + anchors.get(m.group(2), "*" + m.group(2)), source, flags=re.MULTILINE)


    text = expand_uses_aliases(text)


    def expand_key_aliases(source: str) -> str:
        """Resolve `key: &name` anchors and `key: *name` aliases as YAML (and so GitHub) does, so every
        checkout's `ref:` is read as the value it runs with. A scalar anchor (`ref: &tui-build-sha-ref ${{ ... }}`,
        #25948) loses its `&name` marker and each `ref: *tui-build-sha-ref` becomes that value; a mapping anchor
        (`with: &build-ref-no-submodules` and its deeper block) is written out under each `with: *name`, re-indented,
        with the aliases inside it already resolved. An alias of a name not anchored above it is left as written."""
        key_anchor = re.compile(r"^( *)((?:- )?[A-Za-z0-9_.-]+): &([A-Za-z0-9_-]+)(?: (.*))?$")
        key_alias = re.compile(r"^( *)((?:- )?[A-Za-z0-9_.-]+): \*([A-Za-z0-9_-]+)\s*$")
        anchors: dict[str, tuple["str | None", "str | list[str]"]] = {}
        open_blocks: list[tuple[str, str, int, int]] = []  # (name, header, key column, out index of its body)
        out: list[str] = []
        # An alias inside a flow collection (`env: {KEY: *zig-key}`) stays an alias, so its anchor keeps its marker
        # there; only block aliases (`key: *name`, a whole value) are written out.
        flow_names = {name for line in source.split("\n") if not key_alias.match(line) and not re.match(r"^ *- \*", line)
                      for name in re.findall(r"(?<![\w&*])\*([A-Za-z0-9_-]+)", line.split(" #")[0])}

        def close(upto_indent: int, comment: bool = False) -> None:
            # A block ends at the first non-blank line indented no deeper than its key. A comment line does not
            # end a mapping or a sequence (YAML skips comments; nightly.yml's `# Why:` at column 2 sits inside
            # `steps: &prebuild-steps`), only a block scalar.
            while open_blocks and open_blocks[-1][2] >= upto_indent:
                if comment and not open_blocks[-1][1]:
                    return
                name, header, base, start = open_blocks.pop()
                end = len(out)
                while end > start and not out[end - 1].strip():
                    end -= 1
                # A comment shallower than the block's body is no part of its value: dropped from the copy.
                anchors[name] = (header, [line[base:] if line.strip() else "" for line in out[start:end]
                                          if not line.strip() or len(line) - len(line.lstrip(" ")) >= base])

        for line in source.split("\n"):
            if line.strip():
                close(len(line) - len(line.lstrip(" ")), comment=line.lstrip().startswith("#"))
            anchor = key_anchor.match(line)
            if anchor:
                indent, key, name, value = anchor.groups()
                value = (value or "").rstrip()
                if value and not re.fullmatch(r"[|>][-+]?", value):
                    anchors[name] = (None, value)
                    out.append(f"{indent}{key}: &{name} {value}" if name in flow_names else f"{indent}{key}: {value}")
                else:
                    # A mapping, or a `|`/`>` block scalar: its body is the deeper lines below.
                    out.append(f"{indent}{key}:" + (f" {value}" if value else ""))
                    open_blocks.append((name, value, len(indent) + (2 if key.startswith("- ") else 0), len(out)))
                continue
            alias = key_alias.match(line)
            if alias and alias.group(3) in anchors:
                indent, key, name = alias.groups()
                header, value = anchors[name]
                if header is None:
                    out.append(f"{indent}{key}: {value}")
                else:
                    base = indent + ("  " if key.startswith("- ") else "")
                    out.append(f"{indent}{key}:" + (f" {header}" if header else ""))
                    # A copy carries no anchors of its own (YAML anchors name one node; an alias copies its value).
                    out.extend(re.sub(r"^( *(?:- )?(?:[A-Za-z0-9_.-]+: )?)&[A-Za-z0-9_-]+(?: |$)", r"\1", f"{base}{body}").rstrip()
                               if body else "" for body in value)
                continue
            out.append(line)
        close(-1)
        return "\n".join(out)


    text = expand_key_aliases(text)
    _raw = (ROOT / ".github/workflows/nightly.yml").read_text()
    check(yaml.safe_load(expand_key_aliases(_raw)) == yaml.safe_load(_raw),
          "nightly.yml with its anchors written out must load as the same workflow")
    # Self-checks: the expansion reads aliases as YAML does.
    _sample = ("    steps:\n      - uses: actions/checkout@x\n        with: &pinned\n          ref: &build-ref ${{ b }}\n"
               "          submodules: false\n      - uses: actions/checkout@x\n        with: *pinned\n"
               "      - uses: actions/checkout@x\n        with:\n          ref: *build-ref\n"
               "      - run: &script |\n          echo one\n\n          echo two\n      - run: *script\n")
    _expanded = expand_key_aliases(_sample)
    check(yaml.safe_load(_expanded) == yaml.safe_load(_sample) and not re.search(r"[&*][a-z]", _expanded),
          f"expand_key_aliases must write out scalar and mapping aliases as YAML reads them:\n{_expanded}")
    check(re.findall(r"^\s+ref: (.*)$", _expanded, re.MULTILINE) == ["${{ b }}"] * 3,
          "every aliased checkout ref must read as its anchored value")
    # A shallow comment inside an anchored step list does not end it (nightly.yml's `# Why:` lines).
    _commented = ("jobs:\n  a:\n    steps: &s\n      - run: one\n\n  # Why: a note\n      - run: two\n"
                  "  b:\n    steps: *s\n")
    _commented_expanded = expand_key_aliases(_commented)
    check(yaml.safe_load(_commented_expanded) == yaml.safe_load(_commented),
          f"expand_key_aliases must keep an anchored list's items after a shallow comment:\n{_commented_expanded}")
    # The job block: from its key to the next job key (two-space indent), no YAML module needed.
    match = re.search(r"^  resolve-nightly-cmux-tui-client:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", text, re.MULTILINE | re.DOTALL)
    job = match.group(1) if match else ""
    check(bool(job), "nightly.yml must keep the resolve-nightly-cmux-tui-client job")
    resolve = job[job.find("id: resolve"):] if "id: resolve" in job else ""
    check("pin-cmux-tui.sh resolve-newest-published" in resolve,
          "the resolve step must use pin-cmux-tui.sh resolve-newest-published")
    check("resolve-commit" not in resolve and "CMUX_TUI_TREE_WAIT_SECONDS" not in resolve,
          "the resolve step must not wait for the tip's tree (resolve-commit / CMUX_TUI_TREE_WAIT_SECONDS)")
    check("CMUX_TUI_TREE_SEARCH_COMMITS:" in resolve,
          "the resolve step must bound the search with CMUX_TUI_TREE_SEARCH_COMMITS")
    check("GITHUB_STEP_SUMMARY" in resolve or "GITHUB_STEP_SUMMARY" in (ROOT / "scripts/cmux-next/pin-cmux-tui.sh").read_text(),
          "the resolver must record the tree and commit in the step summary")
    outputs = re.search(r"^    outputs:\n((?:^      .*\n)+)", job, re.MULTILINE)
    for name in ("commit", "key", "source_commit"):
        check(bool(outputs) and re.search(rf"^      {name}:", outputs.group(1), re.MULTILINE) is not None,
              f"resolve-nightly-cmux-tui-client must output {name}")
    # With one-mini mode off: the smaller limit (one-mini mode adds room for glaeda's capacity wait before
    # the job starts, tests/test_nightly_mini_gate_timeouts.py).
    timeout = re.search(r"^    timeout-minutes: (?:\$\{\{ )?(?:vars\.CI_NIGHTLY_MINI != '' && \d+ \|\| )?(\d+)",
                        job, re.MULTILINE)
    # It waits on nothing but GitHub's API budget: 60 of its minutes are the hour gh_budget_wait.sh may
    # wait for a rate-limit reset (tests/test_gh_budget_wait.py); its own work stays within 20.
    budget_wait = 60 if "scripts/ci/gh_budget_wait.sh --install" in job else 0
    check(bool(timeout) and int(timeout.group(1)) <= 20 + budget_wait,
          "a resolver that never waits needs no 55-minute timeout")
    depth = re.search(r"fetch-depth: (\d+)", job)
    check(bool(depth) and (int(depth.group(1)) == 0 or int(depth.group(1)) > 50),
          "the checkout must hold the search window (fetch-depth > 50)")

    # Build at the resolved commit: app and daemon always come from the same commit.
    # Every job that checks out the source (except decide, the resolver itself and the
    # scheduled cache warmers, which ship nothing) checks out the resolver's build_sha.
    # main's NIGHTLY, RC and nightly-next all run these same jobs.
    RESOLVE = "resolve-nightly-cmux-tui-client"
    BUILD_SHA = "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}"
    jobs_text = text[text.index("\njobs:\n"):]
    blocks = dict(re.findall(r"^  ([A-Za-z0-9_-]+):\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", jobs_text, re.MULTILINE | re.DOTALL))
    # find-nightly-next-recovery and recover-nightly-next-notarization continue an
    # EARLIER run's build with this run's tools; this run's build commit does not
    # apply to them (the recovered build carries its own, from its manifest).
    # The cmux NIGHTLY-identity jobs (sign-, verify- and publish-nightly-identity-legacy)
    # build nothing: the signing job downloads this run's prepared app and makes a
    # temporary NEXT DMG when available, or a published DMG for a continuation,
    # re-signs that build as cmux NIGHTLY and publishes it with this run's tools;
    # verify checks out the build's own commit only for its license check
    # (cx-x7hwx, cx-vws1x).
    # legacy-identity-target checks out only to run
    # scripts/ci/nightly-next-legacy-target.py, which compares the feeds and admits
    # the current signed artifact beside publication; it builds and ships nothing.
    # verify-recovered-nightly-next smokes the DMG recover-nightly-next-notarization
    # continued, with this run's tools. promote-nightly-next and its -acked job run
    # only on main and check out the promote guard at github.sha; they move a branch
    # and build nothing (#21049). route-visual-gate-nightly checks out only the
    # runner-routing scripts at github.sha to pick a capture host, and
    # visual-gate-nightly-verdict only the mode script to read the gate's job; the
    # gate itself checks out the resolved build commit.
    # The advisory attester uses workflow controls and the already-built artifact;
    # its checkout contributes no shipped bytes. republish-nightly-next runs this
    # workflow's fetch script against another run's already-verified artifacts.
    # early-nightly-webviews runs the webview checks on the tip before the signer
    # and ships nothing; its red_sha names that tip for the retry loop to skip.
    # build-live-code-variant, prepare-live-code-variant (the graft, off the signer: RFD 0217, cmux#82119)
    # and sign-live-code-variant run after the feed is
    # written and build nightly-next-one's own build_sha, the commit it published
    # (docs/cmux-next/live-code.md); their checkout is this workflow's tooling.
    workflow_jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
    workflow_sha = "${{ github.sha }}"
    matrix_tools = {
        ".gitmodules", "scripts/ci/macos_matrix_gate.py", "scripts/ci/github_refusal.py",
        "scripts/ci/nightly-steps/macos-matrix-gate.sh", "scripts/ci/nightly-steps/toolchain-verify.sh",
        "scripts/ci/nightly-steps/inline-18-report-where-the-leg-stood.sh",
        "scripts/ci/lib/signing-runtime-guard.sh", "scripts/ci/gh_http.py", "scripts/ci/deadline_http.py",
        "scripts/fuzz/macos-matrix", "rust-toolchain.toml",
        "**/rust-toolchain.toml", ".node-version", ".node-version-22",
    }
    # Each job's tooling checkouts, in order, with the exact sparse paths of each (one set: every checkout).
    admission_tools = {"scripts/ci", ".github/scripts/nightly"}
    tool_checkouts = {
        "admit-nightly-next-source": (1, admission_tools),
        "release-unadopted-nightly-next-source": (1, admission_tools),
        "admit-manual-nightly-next-source": (1, admission_tools),
        "release-manual-nightly-next-source": (1, admission_tools),
        # Supersedes queued nightly-next runs before anything builds; it ships nothing.
        "supersede-queued-nightly-next": (1, {"scripts/ci"}),
        "macos-matrix-vm": (1, matrix_tools),
        "macos-matrix-vm-fallback": (1, matrix_tools),
        # The host git mirror first, then actions/checkout, which also names cmux-infra's scripts/ci overlay path.
        "publish-nightly-reel": (2, [{"scripts", ".github/actions/pr-media-publish"},
                                     {"scripts", ".github/actions/pr-media-publish", "/scripts/ci/"}]),
        # The shadow comparison reads recent git history. It produces no public release.
        "shadow-release-publisher": (1, {"/*", "!/cmux-next-ios/verify/"}),
        # Packs create-dmg for the signer from this workflow's own scripts (the signer fetches no source): the host
        # git mirror first, then actions/checkout, both with exactly the kit's files. It builds no app source.
        "pack-nightly-dmg-kit": (2, {
            "/scripts/create-dmg-kit.sh", "/scripts/ci/nightly-steps/install-create-dmg.sh",
            "/scripts/ci/nightly-steps/net-retry.sh", "/scripts/ci/toolchain-r2.sh",
            "/scripts/ci/toolchain-archives.sha256", "/scripts/ci/r2-cache.sh", "/scripts/ci/lan_cache_fetch.py",
            "/scripts/ci/run_with_timeout.py", "/scripts/ci/ci_process_tree.py", "/scripts/ci/ensure-setup-node.sh",
            "/.gitmodules",
        }),
        # The signer shadow's compare (RFD 0265), its own job after nightly-next-one: the shadow action and the
        # manifest script at the workflow commit. It ships nothing and is continue-on-error.
        "signer-shadow-compare": (1, {
            "/.github/actions/", "/.gitmodules", "/scripts/ci/deadline_http.py", "/scripts/ci/fleet_client_fetch.py",
            "/scripts/ci/timeout.sh", "/scripts/signed-app-manifest.py",
        }),
    }
    for name, (count, sparse_paths) in tool_checkouts.items():
        if name not in workflow_jobs:
            continue
        checkouts = [
            step.get("with", {}) for step in workflow_jobs[name]["steps"]
            if step.get("uses", "").startswith(("actions/checkout@", "./.github/actions/mirror-checkout"))
        ]
        check(len(checkouts) == count, f"{name} must keep its tooling checkout")
        for index, checkout in enumerate(checkouts):
            expected_paths = sparse_paths[index] if isinstance(sparse_paths, list) and index < len(sparse_paths) else sparse_paths
            ref = workflow_sha
            if name == "publish-nightly-reel" and not any(step.get("id") == "clips" for step in workflow_jobs[name]["steps"]):
                ref = "${{ needs.published-build.outputs.resolve_build_sha }}"
            check(checkout.get("ref") == ref, f"{name} must pin its tooling checkout to {ref}")
            sparse = checkout.get("sparse-checkout", checkout.get("sparse", ""))
            # The named tooling paths, plus exactly the files tests/test_ci_standalone_files.py --fix writes into
            # the list: what a script in the list reaches by import or `source` (its static_refs). Any other
            # extra fails, a scripts/ file nothing in the list imports as much as a build-tree path.
            beyond = sparse_beyond_closure(set(sparse.split()), expected_paths)
            check(beyond == expected_paths, f"{name} must check out its expected tooling paths: {sorted(beyond)}")
    # The closure allowance admits only what the listed scripts import: an unrelated scripts/ file, or a build-tree
    # path, beside the named tooling paths still fails (review of cmux#81507, F1).
    for extra in ("scripts/merge-main.sh", "Sources/AppDelegate.swift"):
        check(sparse_beyond_closure({"scripts/ci", extra}, {"scripts/ci"}) != {"scripts/ci"},
              f"the tooling sparse check must reject an unrelated extra path: {extra}")
    exempt = {"early-nightly-webviews", "build-live-code-variant", "prepare-live-code-variant", "sign-live-code-variant","republish-nightly-next", "attest-nightly-remote-daemon", "decide", "runner-preflight", RESOLVE, "route-visual-gate-nightly", "visual-gate-nightly-verdict", "refresh-compilation-cache", "refresh-test-compilation-cache", "probe-nightly-tag-permission",
              "find-nightly-next-recovery", "recover-nightly-next-notarization", "verify-recovered-nightly-next",
              "sign-nightly-identity-legacy", "verify-nightly-identity-legacy", "verify-nightly-identity-legacy-pool",
              "publish-nightly-identity-legacy", "legacy-identity-target", "promote-nightly-next", "promote-nightly-next-acked",
              # Build, sign and publish the deltas after the feed from nightly-next-one's own build_sha (already the
              # resolved commit); cmux#81951 (RFD 0217) splits the job into prebuild, sign and publish.
              "nightly-next-deltas-prebuild", "nightly-next-deltas", "nightly-next-deltas-publish",
              # Checks out only scripts/ (the R2 reader); its DMG is nightly-next-one's tested one, by digest.
              "nightly-next-variant-from-r2", *tool_checkouts}
    # publish-nightly checks out the build it selected: this run's resolved build
    # commit, or a recovered earlier build's own build commit.
    SELECTED_SHA = "${{ steps.source.outputs.build_sha }}"
    # The jobs after the feed run in the dispatched post-publish run too, which has no resolver: they read the
    # resolver's build_sha (and publish-nightly's selected one) from published-build, which needs the resolver in the
    # run that published and carries the same fields to the dispatched run (scripts/ci/nightly_published_build.py).
    PUBLISHED_BUILD = "published-build"
    TAIL_BUILD_SHA = "${{ needs.published-build.outputs.resolve_build_sha }}"
    # publish-nightly-next-github copies that same selected build to the GitHub release.
    PUBLISHED_SHA = "${{ needs.published-build.outputs.publish_build_sha }}"

    def tooling_checkout(body: str) -> "tuple[int, int] | None":
        """The publication-tooling checkout of a job: `ref: github.sha` into .publish-tooling whose
        whole sparse-checkout value names only paths under scripts/, nothing else (a `/*` line would
        be the whole tree at the workflow's commit). Its span, the one stretch to drop before the build-ref check."""
        # `sparse:` is the mirror-checkout action's input (.github/actions/mirror-checkout): the same
        # scripts-only tree from the host's git mirror, tried before its actions/checkout fallback.
        match = re.search(r"^( +)ref: \$\{\{ github\.sha \}\}\n\1path: \.publish-tooling\n\1sparse(?:-checkout)?: (.*)\n", body, re.MULTILINE)
        if not match:
            return None
        indent, value = match.group(1), match.group(2).strip()
        rest = body[match.end():]
        # The value runs to the first non-blank line indented no deeper than its key; blank lines
        # inside it are part of it, so a later `/*` is still read. That holds for a `|` block and
        # for a plain scalar continued on deeper lines alike.
        lines = rest.splitlines(keepends=True)
        end = next((i for i, line in enumerate(lines) if line.strip() and not line.startswith(indent + " ")), len(lines))
        while end and not lines[end - 1].strip():
            end -= 1
        continuation = [line.strip() for line in lines[:end] if line.strip()]
        if value == "|":
            paths = continuation
        elif continuation:
            return None
        else:
            paths = [value]
        # .gitmodules is listed so actions/checkout's submodule foreach never fetches it lazily
        # (tests/test_sparse_checkout_keeps_gitmodules.py); it is one metadata file, no source.
        paths = [path for path in paths if path not in (".gitmodules", "/.gitmodules")]
        if not paths or not all(re.fullmatch(r"scripts(/(?!\.+(/|$))[\w.-]+)*", path) for path in paths):
            return None
        return match.start(), match.end() + len("".join(lines[:end]))


    for bad in ("scripts/ci/x.py\n            /*", "/*", "scripts/../Sources"):
        sample = ("          ref: ${{ github.sha }}\n          path: .publish-tooling\n          sparse-checkout: |\n"
                  + "".join(f"            {p}\n" for p in bad.split("\n            ")))
        check(tooling_checkout(sample) is None, f"a tooling checkout of {bad!r} must not be exempt")
    check(tooling_checkout("          ref: ${{ github.sha }}\n          path: .publish-tooling\n          sparse-checkout: |\n"
                           "            scripts/ci/x.py\n\n            /*\n") is None,
          "a `/*` after a blank line in the sparse list must not be exempt")
    check(tooling_checkout("          ref: ${{ github.sha }}\n          path: .publish-tooling\n          sparse-checkout: scripts\n\n"
                           "            /*\n          sparse-checkout-cone-mode: false\n") is None,
          "a `/*` continuing the inline sparse value must not be exempt")
    check(tooling_checkout("\n  ref: ${{ github.sha }}\n\n  path: .publish-tooling\n\n  sparse-checkout: scripts\n\n    /*\n"
                           "  sparse-checkout-cone-mode: false\n") is None,
          "blank lines between the keys must not hide a `/*` continuation")
    check(tooling_checkout("          ref: ${{ github.sha }}\n          path: .publish-tooling\n          sparse-checkout: scripts\n"
                           "          sparse-checkout-cone-mode: false\n") is not None,
          "a sibling key after the inline sparse value ends it")
    safe = "          ref: ${{ github.sha }}\n          path: .publish-tooling\n          sparse-checkout: |\n            scripts/ci/x.py\n"
    twice = safe + "      - uses: actions/checkout@v4\n        with:\n" + safe + "            /*\n"
    start, end = tooling_checkout(twice)
    check("${{ github.sha }}" in twice[:start] + twice[end:],
          "dropping the tooling checkout must leave a second checkout that shares its text but adds `/*`")
    check(tooling_checkout("          ref: ${{ github.sha }}\n          path: .publish-tooling\n          sparse: |\n"
                           "            scripts/ci/x.py\n            /*\n") is None,
          "a mirror-checkout `sparse:` list with `/*` must not be exempt")
    check(tooling_checkout("          ref: ${{ github.sha }}\n          path: .publish-tooling\n          sparse-checkout: scripts\n") is not None,
          "publish-nightly's `sparse-checkout: scripts` is the tooling checkout")

    shipping = [name for name, body in blocks.items() if name not in exempt and "actions/checkout@" in body]
    # The signer consumes the prepared app and its scripts/inputs pack. It must not
    # fetch the source tree or a host git mirror, since signing is isolated from
    # compilation and source reads. Its trusted controls checkout is handled below.
    signer = blocks.get("build-sign-notarize-nightly", "")
    signer_needs = re.search(r"^    needs: \[(.*)\]", signer, re.MULTILINE)
    check(bool(signer_needs) and RESOLVE in signer_needs.group(1),
          "build-sign-notarize-nightly must need the resolver that publishes signing inputs")
    check("build-sign-notarize-nightly" not in shipping,
          "build-sign-notarize-nightly must receive signing inputs without a source checkout")
    check("actions/checkout@" not in signer and "./.github/actions/mirror-checkout" not in signer,
          "build-sign-notarize-nightly must not fetch source or use a host git mirror")
    check("nightly-signing-inputs-${{ github.sha }}" in signer,
          "build-sign-notarize-nightly must download this run's signing inputs artifact")
    check("WANT_SHA256: ${{ needs.resolve-nightly-cmux-tui-client.outputs.signing_inputs_sha256 }}" in signer,
          "build-sign-notarize-nightly must verify the resolver's signing inputs digest")
    for name in ("build-nightly-app", "publish-nightly", "build-nightly-ghostty-cli-helper"):
        check(name in shipping, f"{name} must check out the source (guard setup)")
    for name in shipping:
        body = blocks[name]
        # A sole, narrowly validated scripts checkout builds and ships no source.
        # Any second checkout still has to meet the resolver/build pin contract.
        tooling = tooling_checkout(body)
        if tooling and body.count("actions/checkout@") == 1:
            continue
        if name == "published-in":
            # It reads the build commit from published-build, which records the resolver's build_sha from its own
            # needs in the run that published; a loop run's dispatched tail reads it from the record that run's
            # dispatch-published-in packed from the same needs.
            dispatch = blocks.get("dispatch-published-in", "")
            dispatch_needs = re.search(r"^    needs: (.*)$", dispatch, re.MULTILINE)
            check(bool(dispatch_needs) and RESOLVE in dispatch_needs.group(1), f"dispatch-published-in must need {RESOLVE}")
            check("nightly_published_build.py pack" in dispatch and "NEEDS: ${{ toJSON(needs) }}" in dispatch,
                  "dispatch-published-in must record the resolved build commit")
            source = blocks.get("published-build", "")
            source_needs = re.search(r"^    needs: (.*)$", source, re.MULTILINE)
            check(bool(source_needs) and RESOLVE in source_needs.group(1), f"published-build must need {RESOLVE}")
            packer = (ROOT / "scripts" / "ci" / "nightly_published_build.py").read_text()
            check("NEEDS: ${{ toJSON(needs) }}" in source
                  and '"resolve-nightly-cmux-tui-client": ("resolve_", ("build_sha",))' in packer,
                  "published-build must record the resolved build commit")
            for ref in re.findall(r"^\s+ref: (.*)$", body, re.MULTILINE):
                check(ref.strip() == TAIL_BUILD_SHA, f"published-in checks out {ref.strip()}, not the published build commit")
            continue
        needs = re.search(r"^    needs: (.*)$", body, re.MULTILINE)
        tail = bool(needs) and PUBLISHED_BUILD in needs.group(1) and name != PUBLISHED_BUILD
        check(bool(needs) and (RESOLVE in needs.group(1) or tail), f"{name} must need {RESOLVE}")
        build_sha = TAIL_BUILD_SHA if tail else BUILD_SHA
        allowed = ({BUILD_SHA, SELECTED_SHA} if name == "publish-nightly"
                   else {build_sha, PUBLISHED_SHA} if name == "publish-nightly-next-github" else {build_sha})
        # The publication tooling (not shipped source) comes from the workflow's own
        # commit, so a recovered older build runs this workflow's scripts. It is a
        # sparse checkout of scripts into .publish-tooling, never the build tree.
        if name == "publish-nightly":
            check(tooling is not None, "publish-nightly must check out its publication tooling at github.sha into .publish-tooling")
        # A mirror-first job has two (the mirror step, then its gated fallback): drop each one.
        while tooling:
            body = body[:tooling[0]] + body[tooling[1]:]
            tooling = tooling_checkout(body)
        if name in {"build-nightly-app", "build-sign-notarize-nightly"}:
            # Unsigned recovery restores bytes instead of compiling them, using
            # this workflow's controls. Its separate source checkout stays pinned.
            # The signer checks its controls out on every run since d5997935ef7: the whole-Mac claim
            # (scripts/ci/signing-runner-claim.sh) runs from them before any secret. Only the keychain
            # controls they carry stay for unsigned recovery.
            control_name = ("Checkout trusted unsigned-resume controls" if name == "build-nightly-app"
                            else "Checkout trusted signing controls")
            control = re.search(rf"^      - name: {re.escape(control_name)}\n.*?(?=^      - name:|\Z)",
                                body, re.MULTILINE | re.DOTALL)
            check(control is not None, f"{name} must keep its explicit unsigned-recovery controls checkout")
            if control and name == "build-nightly-app":
                check("if: inputs.nightly_next_unsigned_run != ''" in control.group(0),
                      f"{name} control checkout must run only during unsigned recovery")
            if control and name == "build-sign-notarize-nightly":
                keychain = re.search(r"^      - name: Install the current signing keychain controls\n.*?(?=^      - name:|\Z)",
                                     body, re.MULTILINE | re.DOTALL)
                check(keychain is not None and "if: inputs.nightly_next_unsigned_run != ''" in keychain.group(0),
                      f"{name} must install the trusted keychain controls only during unsigned recovery")
            if control:
                refs = re.findall(r"^\s+ref: (.*)$", control.group(0), re.MULTILINE)
                check(refs == ["${{ github.sha }}"], f"{name} recovery controls must come from this workflow's commit")
                if name == "build-sign-notarize-nightly":
                    check("path: .nightly-signing-control" in control.group(0),
                          "signing controls must not replace the original source checkout")
                body = body.replace(control.group(0), "")
        # The fleet signer shadow (RFD 0265) signs a copy beside the real signer and ships nothing: its `ref` input
        # names the workflow commit for its own submit script and entitlements. It stays continue-on-error, so it
        # can never gate or replace what ships; any other step's ref still has to be the resolved build commit.
        for shadow in re.findall(r"^      - name: [^\n]*\n(?:        [^\n]*\n)*?        uses: \./\.github/actions/nightly-sign-shadow\n"
                                 r"(?:        [^\n]*\n)*", body, re.MULTILINE):
            if "continue-on-error: true" in shadow and re.search(r"^          ref: \$\{\{ github\.sha \}\}$", shadow, re.MULTILINE):
                body = body.replace(shadow, "")
        for ref in re.findall(r"^\s+ref: (.*)$", body, re.MULTILINE):
            check(ref.strip() in allowed, f"{name} checks out {ref.strip()}, not the resolved build commit")
        # hq#26225's app-input manifest step reads the tip only to compare: app_build_manifest.py writes nothing unless
        # the published commit (BUILD_SHA) is the one the digest was computed for (HEAD_SHA).
        manifest = re.search(r"^      - name: Write the build manifest for this app-input digest\n.*?(?=^      - |\Z)",
                             body, re.MULTILINE | re.DOTALL)
        if manifest:
            check("app_build_manifest.py" in manifest.group(0) and "BUILD_SHA: ${{ steps.source.outputs.build_sha }}"
                  in manifest.group(0), f"{name}'s manifest step compares the tip with the built commit")
            body = body.replace(manifest.group(0), "")
        for line in body.splitlines():
            if "needs.decide.outputs.head_sha" in line or "needs.decide.outputs.short_sha" in line:
                check("|| needs.decide.outputs.head_sha" in line,
                      f"{name} still uses the tip outside a cache key: {line.strip()}")
    published_build_needs = re.search(r"^    needs: (.*)$", blocks.get(PUBLISHED_BUILD, ""), re.MULTILINE)
    check(bool(published_build_needs) and RESOLVE in published_build_needs.group(1),
          f"{PUBLISHED_BUILD} must need {RESOLVE}: it carries the resolved build commit to the jobs after the feed")
    # published-in exists, checks out source, and pins one ref: the checked record's build commit. The host's
    # git mirror tries it first and actions/checkout is the fallback, so both name that same commit.
    published_refs = re.findall(r"^\s+ref: (.*)$", blocks.get("published-in", ""), re.MULTILINE)
    check(bool(published_refs) and {ref.strip() for ref in published_refs} == {TAIL_BUILD_SHA},
          f"published-in must check out exactly the published build commit, not {published_refs}")
    check("published-in" in shipping, "published-in must check out the source (guard setup)")
    check(not re.search(r"^    if: .*build_only", blocks.get(RESOLVE, ""), re.MULTILINE),
          "the resolver must run for build_only too, so every app build has a build commit")
    for output in ("build_sha", "build_short_sha", "tip_sha", "behind", "behind_hours"):
        check(re.search(rf"^      {output}:", blocks.get(RESOLVE, ""), re.MULTILINE) is not None,
              f"{RESOLVE} must output {output}")
    check('CMUX_TUI_TREE_MAX_AGE_HOURS: "24"' in blocks.get(RESOLVE, ""), "the resolver must bound the age at 24 h")
    publish = blocks.get("publish-nightly", "")
    check(f"OWN_BUILD_SHA: {BUILD_SHA}" in publish,
          "publish-nightly must select this run's resolved build commit for its own build")
    for needle in ("outputs.tip_sha", "outputs.behind }}", "outputs.behind_hours"):
        check(publish.count(needle) >= 2, f"both nightly release bodies must record {needle}")

    # The publication check compares the RESOLVED build commit, not the tip, with
    # the published marker: a run whose resolved commit is already published builds
    # nothing (the tip may move while its tree is unpublished). The app build keys
    # its Xcode compilation cache by the commit it builds.
    check(re.search(r"^      force: \$\{\{ steps\.decide\.outputs\.force \}\}", blocks.get("decide", ""), re.MULTILINE) is not None,
          "decide must output force")
    check("setOutput('force'" in blocks.get("decide", ""), "decide must set its force output")
    resolver = blocks.get(RESOLVE, "")
    check(re.search(r"^      already_published: \$\{\{ steps\.build\.outputs\.already_published \}\}", resolver, re.MULTILINE) is not None,
          f"{RESOLVE} must output already_published")
    check("needs.decide.outputs.published_sha" in resolver and "needs.decide.outputs.force" in resolver,
          "already_published must compare build_sha with decide's published_sha and honor force")
    for name in ("build-nightly-ghostty-cli-helper", "build-nightly-app", "build-sign-notarize-nightly", "publish-nightly"):
        job_if = re.search(r"^    if: (.*)$", blocks.get(name, ""), re.MULTILINE)
        check(bool(job_if) and f"needs.{RESOLVE}.outputs.already_published != 'true'" in job_if.group(1),
              f"{name} must skip a resolved commit that is already published")
    for line in blocks.get("build-nightly-app", "").splitlines():
        if "key: xcode-compilation-release-" in line:
            check(line.rstrip().endswith(BUILD_SHA), f"build-nightly-app cache key must use build_sha: {line.strip()}")

    test = ROOT / "scripts/cmux-next/tests/pin-cmux-tui-resolve-newest.test.sh"
    result = subprocess.run(["bash", str(test)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    check(result.returncode == 0, f"{test.name} failed:\n{result.stdout}{result.stderr}")
    check_tree_read_pool()




def prebuilt_client_reads_no_tree() -> bool:
    """Run the bundle script on a prebuilt app, plain and as an RC preparation, in a folder that holds nothing but that
    app, with a PATH of `sed` and `head` alone: it keeps the app's client and starts no other program, so no tree read."""
    script = ROOT / "scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh"
    for rc_prepare in ("", "1" * 40):
        with tempfile.TemporaryDirectory() as directory:
            work, tools = Path(directory, "work"), Path(directory, "tools")
            version = work / "build-universal/Build/Products/Release/cmux.app/Contents/Resources/bin/cmux-tui.version"
            version.parent.mkdir(parents=True)
            version.write_text(f"commit={'a' * 40}\nkey=tree-key\n")
            tools.mkdir()
            for tool in ("sed", "head"):
                (tools / tool).symlink_to(shutil.which(tool))
            output = Path(directory, "output")
            result = subprocess.run([shutil.which("bash"), str(script)], cwd=work, capture_output=True, text=True, timeout=30,
                                    env={"PATH": str(tools), "GITHUB_OUTPUT": str(output), "CMUX_PREBUILT_APP": "1",
                                         "CMUX_TUI_RC_PREPARE": rc_prepare, "GITHUB_JOB": "nightly-next-one"})
            if (result.returncode or "command not found" in result.stderr or "No such file" in result.stderr
                    or output.read_text().splitlines() != [f"commit={'a' * 40}", "key=tree-key", "tree=exact"]):
                print(f"bundle script on a prebuilt app (rc_prepare={bool(rc_prepare)}): exit {result.returncode}\n{result.stderr[-800:]}")
                return False
    return True


def check_tree_read_pool():
    workflow_jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
    readers = {"Resolve cmux-tui client commit", "Prefetch the cmux-tui client while the tree publishes",
               "Bundle the cmux-tui client"}
    seen = set()
    for name, job in workflow_jobs.items():
        pool_at = -1
        for i, step in enumerate(job.get("steps", [])):
            step_name = step.get("name")
            if step_name == "Select the GitHub App pool for cmux-tui tree reads":
                pool_at = i
                tokens = step.get("env", {}).get("CI_POOL_TOKENS", "")
                for token in (*[f"CI_POOL_TOKEN_{n}" for n in range(1, 6)], "CI_READ_POOL_TOKEN_1"):
                    check(f"secrets.{token} " in tokens, f"{name} tree pool must include {token}")
                check(step.get("run") == "python3 scripts/ci/ci_pool_tokens.py", f"{name} must reuse the pool picker")
            if step_name not in readers:
                continue
            seen.add(step_name)
            env = step.get("env", {})
            names = [s.get("name") for s in job.get("steps", [])]
            no_compile = "Stop when no prebuilt app arrived (the signer does not compile)"
            if step_name == "Bundle the cmux-tui client" and no_compile in names:
                # cmux#82009: the signer no longer compiles. It stops before this step when no prebuilt app
                # arrived, and on a prebuilt app the bundle script re-emits the app's own client before any tree
                # read, so the job reads no tree and selects no read pool.
                check(names.index(no_compile) < i and pool_at == -1 and prebuilt_client_reads_no_tree(),
                      f"{name}/{step_name} must read no tree: it follows the no-compile stop and keeps the prebuilt client")
            else:
                check(0 <= pool_at < i, f"{name}/{step_name} must select the read pool first")
            check(env.get("CMUX_TUI_TREE_READ_TOKEN") == "${{ env.CI_POOL_GH_TOKEN }}"
                  and env.get("CMUX_TUI_TREE_READ_SPARES") == "${{ env.CI_POOL_GH_TOKEN_SPARES }}",
                  f"{name}/{step_name} must forward the ordered tree read pool")
            if step_name == "Bundle the cmux-tui client":
                check(env.get("GH_TOKEN") == "${{ github.token }}"
                      and "steps.tree-dispatch-token.outputs.token" in env.get("GH_TOKEN_SPARES", ""),
                      f"{name} must keep dispatch on its Actions-write credentials")
    check(seen == readers, "the resolver, prefetch and bundle must all use the tree read pool")

    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)
        calls = path / "calls"
        curl = path / "curl"
        curl.write_text('''#!/usr/bin/env bash
while (( $# )); do
  case "$1" in
    -D) headers="$2"; shift 2 ;;
    -H) [[ "$2" != Authorization:* ]] || token="${2##* }"; shift 2 ;;
    *) shift ;;
  esac
done
echo "$token" >> "$TREE_TEST_CALLS"
case "$token" in
  expired) printf 'HTTP/2 401\\r\\n' > "$headers" ;;
  spent) printf 'HTTP/2 403\\r\\nX-RateLimit-Remaining: 0\\r\\n' > "$headers" ;;
  live|workflow) printf 'HTTP/2 200\\r\\n' > "$headers"; echo '{"workflow_runs":[]}' ;;
  *) exit 2 ;;
esac
''')
        curl.chmod(0o700)
        env = dict(os.environ, PATH=f"{tmp}{os.pathsep}{os.environ['PATH']}", TREE_TEST_CALLS=str(calls),
                   GH_TOKEN="workflow", GH_TOKEN_SPARES="dispatch", CMUX_TUI_TREE_READ_SPARES="spent")
        pin = ROOT / "scripts/cmux-next/pin-cmux-tui.sh"
        for primary, expected in (("live", ["live"]), ("expired", ["expired", "spent", "workflow"]),
                                  ("", ["workflow"])):
            calls.write_text("")
            result = subprocess.run(["bash", str(pin), "runs-state", "1" * 40], cwd=ROOT,
                                    env=dict(env, CMUX_TUI_TREE_READ_TOKEN=primary),
                                    capture_output=True, text=True, timeout=15)
            check(result.returncode == 0 and result.stdout.strip() == "none" and calls.read_text().splitlines() == expected,
                  f"tree reads with primary {primary!r} must use {expected}: {result.stdout}{result.stderr}")


if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    run_checks()
    if failures:
        print("FAIL: nightly cmux-tui resolve\n  " + "\n  ".join(failures))
        sys.exit(1)
    print("PASS: nightly cmux-tui resolve")
