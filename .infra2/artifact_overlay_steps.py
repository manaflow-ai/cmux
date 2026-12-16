#!/usr/bin/env python3
"""Lay ci-infra/stable inside each cmux reader job (RFD 0284).

Usage: artifact_overlay_steps.py CMUX_ROOT [WORKFLOW_FILE_NAME...]
Adds a `./.github/actions/ci-infra-lay` step before each reader of scripts/ci (or a copied test) in a job that lays
none yet; a job that already lays is left as it is (tests/test_ci_infra_overlay_steps.py judges it). The ci-infra-overlay job and its artifact lays are retired
(cmux#82568): this writes only the inline form, and refuses a workflow that still carries the old one. Edits source
ranges so workflow expressions, YAML anchors and unrelated steps survive the rewrite.
"""
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

# The retired form (cmux#82568): a ci-infra-overlay job and download-artifact lays of its ci-infra-overlay-* artifact.
RETIRED_JOB = "ci-infra-overlay"
RETIRED_ARTIFACT = re.compile(r"ci-infra-(?:overlay|tests)-")
# Keep the checked-in script policy aligned with test_ci_infra_overlay_steps.py.
CHECKED_IN_WORKFLOWS = {
    "auto-resume-nightly-notarization.yml", "bench-baselines-nightly.yml", "billing-nightly.yml",
    "ios-internal-nightly-trigger.yml", "ios-internal-nightly.yml", "nightly-compilation-cache.yml",
    "nightly-golden-compile.yml", "nightly-interaction-latency.yml", "nightly-next-canary.yml",
    "nightly-next-feed-watch.yml", "nightly-next-health.yml", "nightly-next-launch-smoke.yml",
    "nightly-next-rollback-drill.yml", "nightly-next-rollback.yml", "nightly-next-supersede.yml",
    "nightly-next-tick.yml", "nightly-next-train.yml", "nightly-next-update-e2e.yml", "nightly-next-verdict.yml",
    "nightly-pr-build.yml", "nightly-speed.yml", "nightly-tag-permission-probe.yml",
    "repair-nightly-appcast-content-types.yml", "resume-nightly-notarization.yml",
    "cmux-tui-tree-loop.yml", "nightly-sim.yml",
}
EXEMPT = {"language-boundaries.yml", "update-homebrew.yml", "nightly.yml", "nightly-sign.yml", "app-ffi-release.yml",
          "changed-tests.yml"} | CHECKED_IN_WORKFLOWS
# A job that must have no needs (cmux tests/test_cmux_tui_dispatch_points_channel.py): it keeps cmux's own copy.
EXEMPT_JOBS = {("cmux-tui-artifacts.yml", "keep-feat-channel")}
TREE_RE = re.compile(r"actions/checkout@|\*a-checkout|mirror-checkout|unpack\.sh unpack|git checkout FETCH_HEAD --|/var/lib/cmux-git/cmux\.git|steps\.checkout\.outcome == 'failure'")
ACTION_PATH = ".github/actions/ci-infra-lay"
ACTION = "./" + ACTION_PATH
# The action called from the workspace root or from a nested cmux checkout (./NESTED/.github/actions/ci-infra-lay).
ACTION_RE = re.compile(r"\./(?:[\w.-]+/)*" + re.escape(ACTION_PATH))
LAY = "Lay ci-stable scripts/ci (RFD 0284)"
TEST_LAY = "Lay ci-stable copied tests"


def step_name(step):
    _, name = get(step, "name")
    return name.value if isinstance(name, yaml.ScalarNode) else None


def node_text(node, ind=""):
    """The node as key: value lines with aliases resolved (a composed alias is the anchored node itself)."""
    if isinstance(node, yaml.ScalarNode):
        return node.value
    if isinstance(node, yaml.SequenceNode):
        return "\n".join(f"{ind}- " + node_text(n, ind + "  ") for n in node.value)
    return "\n".join(f"{ind}{k.value}: " + node_text(v, ind + "  ") for k, v in node.value)


def get(node, key):
    if isinstance(node, yaml.MappingNode):
        for k, v in node.value:
            if isinstance(k, yaml.ScalarNode) and k.value == key:
                return k, v
    return None, None


def line_start(text, idx):
    return text.rfind("\n", 0, idx) + 1


def above_comments(text, idx, col):
    """Move idx (a line start) up over comment lines indented at least col - 2."""
    while idx > 0:
        prev = line_start(text, idx - 1)
        line = text[prev:idx - 1]
        s = line.lstrip(" ")
        if s.startswith("#") and len(line) - len(s) >= col - 2:
            idx = prev
        else:
            break
    return idx


def cmux_tree(step_text):
    if not TREE_RE.search(step_text):
        return False
    m = re.search(r"^\s*repository:\s*([^\n]+)", step_text, re.M)
    return not m or m.group(1).strip("'\"") in ("manaflow-ai/cmux", "${{ github.repository }}")


def path_prefix(value):
    p = value.rstrip("/")
    return "" if p in (".", "") else p + "/"


def tree_path(step):
    _, options = get(step, "with")
    _, path = get(options, "path")
    return path_prefix(path.value) if isinstance(path, yaml.ScalarNode) else ""


def reader_path(doc, job, step, fallback):
    """Run-step working-directory wins over job and workflow defaults, including runner expressions."""
    _, cwd = get(step, "working-directory")
    if cwd is None:
        for owner in (job, doc):
            _, defaults = get(owner, "defaults")
            _, run = get(defaults, "run")
            _, cwd = get(run, "working-directory")
            if cwd is not None:
                break
    if isinstance(cwd, yaml.ScalarNode):
        return path_prefix(cwd.value)
    # actions/checkout's path does not change the workspace-relative default for shell steps.
    return "" if get(step, "run")[1] is not None else fallback


def condition(step):
    _, cond = get(step, "if")
    if cond is None:
        return None
    c = re.sub(r"\s+", " ", cond.value.strip())
    return re.sub(r"^\$\{\{\s*(.*?)\s*\}\}$", r"\1", c)


def field(node, key, default=""):
    _, value = get(node, key)
    return value.value if isinstance(value, yaml.ScalarNode) else default


def lay_kind(step):
    uses = field(step, "uses")
    options = get(step, "with")[1]
    if ACTION_RE.fullmatch(uses):
        return field(options, "what", "scripts")
    return None


def retired_form(text):
    """Where the workflow still carries the retired ci-infra-overlay form, as 'job' or 'job: step' strings."""
    out = []
    _, jobs = get(yaml.compose(text), "jobs")
    for key, job in (jobs.value if isinstance(jobs, yaml.MappingNode) else []):
        if key.value == RETIRED_JOB or "ci-infra-overlay.yml" in field(job, "uses"):
            out.append(f"{key.value}: the ci-infra-overlay job")
        needs = [item.value for k, v in (job.value if isinstance(job, yaml.MappingNode) else []) if k.value == "needs"
                 for item in (v.value if isinstance(v, yaml.SequenceNode) else [v]) if isinstance(item, yaml.ScalarNode)]
        if RETIRED_JOB in needs or "needs.ci-infra-overlay." in field(job, "if"):
            out.append(f"{key.value}: needs ci-infra-overlay")
        _, steps = get(job, "steps")
        for step in (steps.value if isinstance(steps, yaml.SequenceNode) else []):
            options = get(step, "with")[1]
            artifact = field(options, "pattern") or field(options, "name")
            if field(step, "uses").startswith(("actions/download-artifact@", "actions/upload-artifact@")) and \
                    RETIRED_ARTIFACT.match(artifact):
                out.append(f"{key.value}: {step_name(step) or field(step, 'uses')} ({artifact})")
    return out


def inline_step(col, kind, dest, cond):
    indent = " " * col
    name = TEST_LAY if kind == "tests" else LAY
    lines = [" " * (col - 2) + "- name: " + name]
    if cond:
        lines.append(f"{indent}if: {json.dumps(cond)}")
    path = dest if dest in ("scripts/ci", "tests") else json.dumps(dest)
    lines.extend([f"{indent}uses: {ACTION}", f"{indent}with:", f"{indent}  path: {path}"])
    if kind == "tests":
        lines.append(f"{indent}  what: tests")
    return "\n".join(lines) + "\n"


def sparse_edits(text, step):
    # Checkout and its pool-mirror alternative can have separate sparse lists.
    for owner, key in (("with", "sparse-checkout"), ("env", "SPARSE")):
        _, value = get(get(step, owner)[1], key)
        if not isinstance(value, yaml.ScalarNode) or not value.value.strip():
            continue
        paths = value.value.splitlines()
        included = False
        for entry in paths:
            pattern = entry.strip().lstrip("!").strip("/").removesuffix("/**")
            if pattern in ("*", ".github", ".github/actions", ACTION_PATH, ACTION_PATH + "/action.yml"):
                included = not entry.strip().startswith("!")
        if included:
            continue
        # The entry follows the list's own form: `/dir/` when every entry reads that way (a pool twin's SPARSE
        # mirrors its checkout's list that way, tests/test_ci_light_jobs_pool_mirror_checkout.py).
        entries = [e.strip() for e in paths if e.strip()]
        entry = "/" + ACTION_PATH + "/" if entries and all(e.startswith("/") and e.endswith("/") for e in entries) else ACTION_PATH
        if value.style == "|":
            raw = text[value.start_mark.index:value.end_mark.index]
            indent = re.search(r"\n( +)\S", raw)[1]
            # Right after the last entry: a block's end mark can sit past its trailing newline and the next key's
            # indentation, and inserting there left a blank entry (tests/test_cmux_next_checkout_retry.py).
            end = value.start_mark.index + len(raw.rstrip())
            yield end, end, "\n" + indent + entry
        else:
            # A quoted newline also works inside a flow-style 'with' mapping.
            yield value.start_mark.index, value.end_mark.index, json.dumps(value.value.rstrip() + "\n" + entry)


def end_of_value(text, node):
    # A block's end mark can be on the next sibling, after its indentation.
    # Use the final child's line, keeping comments on the next field intact.
    if isinstance(node, (yaml.MappingNode, yaml.SequenceNode)) and not node.flow_style and node.value:
        last = node.value[-1]
        return end_of_value(text, last[1] if isinstance(node, yaml.MappingNode) else last)
    end = node.end_mark.index
    if end and text[end - 1] == "\n":
        return end
    return text.find("\n", end) + 1 or len(text)


def reader_kinds(step, content, tests):
    if any("scripts/ci" in line for line in content.splitlines() if not line.lstrip().startswith("#")):
        yield "scripts"
    run = field(step, "run")
    if ("changed_test_files.py" in run and "--run" in run) or any(t in content for t in tests):
        yield "tests"


def plan(text, filename, tests):
    doc = yaml.compose(text)
    _, jobs = get(doc, "jobs")
    if not isinstance(jobs, yaml.MappingNode):
        return text, 0
    edits = []
    additions = {}
    for key, job in jobs.value:
        _, steps = get(job, "steps")
        if not isinstance(steps, yaml.SequenceNode):
            continue
        # A job that already lays keeps its lays where they are: a run step in backend/ that calls
        # "$GITHUB_WORKSPACE/scripts/ci/x.sh" reads the root copy, and moving the lay to its working directory broke it.
        if filename in EXEMPT or (filename, key.value) in EXEMPT_JOBS or any(lay_kind(s) for s in steps.value):
            continue
        checkouts, laid = [], set()
        uses_action = False
        for step in steps.value:
            content = node_text(step)
            if cmux_tree(content):
                if tree_path(step) == ".ci-pool-mint/":
                    continue
                checkouts.append(step)
                laid.clear()
                continue
            if not checkouts or ".ci-pool-mint/scripts/ci" in content:
                continue
            for kind in reader_kinds(step, content, tests):
                dest = reader_path(doc, job, step, tree_path(checkouts[-1])) + ("tests" if kind == "tests" else "scripts/ci")
                c = condition(step)
                if (dest, None) in laid or (dest, c) in laid:
                    continue
                if filename != "auto-triage.yml" or not any(path == dest for path, _ in laid):
                    col = step.start_mark.column
                    at = above_comments(text, line_start(text, step.start_mark.index), col)
                    additions[at, kind] = inline_step(col, kind, dest, c)
                    laid.add((dest, c))
                    uses_action = True
        if uses_action:
            for step in checkouts:
                edits.extend(sparse_edits(text, step))
    count = len(additions)
    # A single reader may need scripts and tests at the same insertion point.
    # Apply reader insertions before sparse additions at the same offset, so
    # the sparse entry stays inside the checkout's block scalar.
    edits = [(at, at, additions.get((at, "scripts"), "") + additions.get((at, "tests"), ""))
             for at in dict.fromkeys(at for at, _ in additions)] + edits
    return apply_edits(text, edits), count


def apply_edits(text, edits):
    # YAML aliases resolve to the same source nodes, so several readers can plan one identical edit.
    for start, end, replacement in sorted(dict.fromkeys(edits), key=lambda edit: (-edit[0], -edit[1])):
        text = text[:start] + replacement + text[end:]
    return text


def duplicate_keys(text):
    """Each mapping key that occurs twice in one mapping, as 'parent.key' (GitHub refuses such a workflow)."""
    out, todo = [], [("", yaml.compose(text))]
    while todo:
        where, node = todo.pop()
        if isinstance(node, yaml.MappingNode):
            seen = set()
            for k, v in node.value:
                key = getattr(k, "value", "?")
                if key in seen:
                    out.append(f"{where}{key}")
                seen.add(key)
                todo.append((f"{where}{key}.", v))
        elif isinstance(node, yaml.SequenceNode):
            todo += [(where, v) for v in node.value]
    return sorted(out)


def main():
    args = sys.argv[1:]
    if not args or args[0].startswith("-"):
        sys.exit(__doc__)
    root = Path(args[0]) / ".github"
    manifest = root / "ci-infra.manifest"
    tests = set()
    if manifest.exists():
        tests = {parts[1] for line in manifest.read_text().splitlines()
                 if len(parts := line.split()) >= 2 and not line.startswith("#") and parts[1].startswith("tests/")}
    only = set(args[1:])
    changed = steps = 0
    retired = []
    for path in sorted((root / "workflows").glob("*.y*ml")):
        if only and path.name not in only:
            continue
        original = path.read_text()
        if path.name == "ci-infra-overlay.yml":
            retired.append(f"{path.name}: the retired reusable workflow")
            continue
        found = retired_form(original)
        if found:
            # Left untouched: an inline lay written beside an artifact lay would hide which one the job reads.
            retired += [f"{path.name}:{where}" for where in found]
            continue
        output, count = plan(original, path.name, tests)
        dups = duplicate_keys(output)
        if dups:
            sys.exit(f"{path.name}: duplicate keys {dups} (a workflow with two of one key is invalid; RFD 0284)")
        if output != original:
            path.write_text(output)
            changed += 1
            steps += count
    print(f"{changed} workflows, {steps} inline lay steps")
    if retired:
        sys.exit("the ci-infra-overlay form is retired (cmux#82568); lay with ./.github/actions/ci-infra-lay "
                 "inside the reader job instead:\n  " + "\n  ".join(retired))


if __name__ == "__main__":
    main()
