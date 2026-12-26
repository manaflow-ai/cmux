#!/usr/bin/env python3
"""Turn the nightly's fuzz findings into one "fuzz: regression for <target>" pull request per target.

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

  regression_pr.py plan DIR   print count=N (targets with a finding) for $GITHUB_OUTPUT
  regression_pr.py open DIR   per target: a branch off HEAD with each minimized input at
                              cmux-tui/crates/<crate>/tests/fuzz_regressions/<target>/<sha1>, pushed with PUSH_TOKEN,
                              and its pull request into BASE opened with GH_TOKEN (gh api)

DIR holds the downloaded fuzz-findings-* artifacts (fuzzctl.py run --out layout: findings.json and
findings/<crate>/<target>/<sha1>). The crate's replay test reads every file in that directory, so the pull request
is red until the fix lands on it: the crash becomes a permanent test. A target that already has an open regression
pull request gets no second one; its new inputs are listed in the run's summary.
"""
from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
from pathlib import Path

LEO = 'Leo, 2026-12-15: "there\'s more wrt optimizing and good code and verification".'


def collect(directory: Path) -> dict[tuple[str, str], dict[str, dict]]:
    groups: dict[tuple[str, str], dict[str, dict]] = {}
    for report in sorted(directory.glob("*/findings.json")):
        flavor = report.parent.name.removeprefix("fuzz-findings-")
        try:
            findings = json.loads(report.read_text()).get("findings", [])
        except (OSError, json.JSONDecodeError):
            continue
        for f in findings:
            data = report.parent / "findings" / f["crate"] / f["target"] / f["sha1"]
            if not data.is_file():
                continue
            groups.setdefault((f["crate"], f["target"]), {})[f["sha1"]] = {**f, "flavor": flavor, "data": str(data)}
    return groups


def git(*args: str, env: dict | None = None) -> str:
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True, env=env).stdout.strip()


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout.strip()


def push(ref: str, branch: str, token: str) -> None:
    auth = base64.b64encode(f"x-access-token:{token}".encode()).decode()
    print(f"::add-mask::{auth}")
    env = dict(os.environ, GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="http.https://github.com/.extraheader",
               GIT_CONFIG_VALUE_0=f"AUTHORIZATION: basic {auth}")
    repo = os.environ["GITHUB_REPOSITORY"]
    git("push", "--force", "--quiet", f"https://github.com/{repo}.git", f"{ref}:refs/heads/{branch}", env=env)


def open_prs(directory: Path) -> int:
    repo, base = os.environ["GITHUB_REPOSITORY"], os.environ.get("BASE", "feat-cmux-next")
    token, run_url = os.environ["PUSH_TOKEN"], os.environ.get("RUN_URL", "")
    start = git("rev-parse", "HEAD")
    summary = []
    for (crate, target), found in sorted(collect(directory).items()):
        title = f"fuzz: regression for {target}"
        existing = gh("api", f"repos/{repo}/pulls?state=open&base={base}&per_page=100", "--paginate",
                      "--jq", f'.[] | select(.title == "{title}") | .html_url')
        if existing:
            summary.append(f"- {crate}/{target}: {len(found)} input(s); {existing.splitlines()[0]} is already open")
            continue
        first = sorted(found)[0]
        branch = f"fuzz-regression/{target}-{first[:10]}"
        git("checkout", "-q", "--detach", start)
        dest = Path("cmux-tui/crates") / crate / "tests" / "fuzz_regressions" / target
        dest.mkdir(parents=True, exist_ok=True)
        rows = []
        for sha, f in sorted(found.items()):
            (dest / sha).write_bytes(Path(f["data"]).read_bytes())
            rows.append(f"| `{sha}` | {f['kind']} | {f['flavor']} | {f['bytes']} | {'yes' if f.get('minimized') else 'no'} |")
        git("add", str(dest))
        git("-c", "user.name=cmux fuzz nightly",
            "-c", "user.email=41898282+github-actions[bot]@users.noreply.github.com",
            "commit", "-q", "-m", title, "-m", f"Found by {run_url}.")
        # Two pushes (cloud-devbox-image-rebake.yml): the base commit first, so GitHub never works out a whole new
        # branch's commits against the repository in one push, then the one regression commit.
        push(start, branch, token)
        push("HEAD", branch, token)
        body = "\n".join([
            LEO, "",
            f"The nightly fuzz run ({run_url}) found {len(found)} input(s) that fail `{target}`'s property in "
            f"`{crate}`. Each is minimized (`cargo fuzz tmin`) and added to `{dest}/`, which the crate's replay "
            "test runs, so this pull request is red until the fix lands on it, and the input stays a test after.",
            "", "| input (sha1) | kind | build | bytes | minimized |", "|---|---|---|---|---|", *rows, "",
            "Reproduce: `cd cmux-tui/crates/" + crate + " && cargo +nightly fuzz run " + target + " ../tests/fuzz_regressions/"
            + target + "/<sha1>` (add `-s none -a` for an input the ub build found).",
        ])
        url = gh("api", "-X", "POST", f"repos/{repo}/pulls", "-f", f"head={branch}", "-f", f"base={base}",
                 "-f", f"title={title}", "-f", f"body={body}", "--jq", ".html_url")
        summary.append(f"- {crate}/{target}: {len(found)} input(s) -> {url}")
    text = "### Fuzz regression pull requests\n\n" + ("\n".join(summary) or "none") + "\n"
    print(text)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as sink:
            sink.write(text)
    return 0


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] not in ("plan", "open"):
        print(__doc__)
        return 2
    directory = Path(argv[2])
    if argv[1] == "plan":
        groups = collect(directory)
        for (crate, target), found in sorted(groups.items()):
            print(f"{crate}/{target}: {len(found)} input(s)", file=sys.stderr)
        print(f"count={len(groups)}")
        return 0
    return open_prs(directory)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
