#!/usr/bin/env python3
"""guardrails.py's main-blocking, raw-blocking, thread-doc and main-hop rules (PL-blocking, plans/cmux-next/threading-model.md).

Each test commits into a throwaway repository and runs `guardrails.check` on what the commit adds. Not on CI
(Lawrence 2026-10-23: no new CI tests, lifted 2026-11-18): run it yourself after a change to those rules:
python3 tests/test_cmux_next_guardrails_blocking.py
"""
import collections
import dataclasses
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

SOURCE = Path(__file__).resolve().parents[1]
PKG = "Packages/macOS/CmuxNext"
UI = f"{PKG}/Sources/CmuxNextUIKit"        # a uiSwiftSettings target: main-actor by default
SERVICE = f"{PKG}/Sources/CmuxNextService"  # a daemonSwiftSettings target: nonisolated by default
SEAMS = f"{PKG}/Sources/CmuxNextCompat/Threading"
MANIFEST = """// swift-tools-version: 6.2
let package = Package(name: "CmuxNext", targets: [
    .target(
        name: "CmuxNextUIKit",
        swiftSettings: uiSwiftSettings
    ),
    .target(
        name: "CmuxNextService",
        swiftSettings: daemonSwiftSettings
    ),
])
"""
DOC = """# threading model

A label `<x>` in prose, and `com.cmuxterm.next.prose-only` outside the section, list nothing.

## Registered threads and queues

- `com.cmuxterm.next.known`, `com.cmuxterm.next.daemon.exit.<pid>`, `cmux-next known thread`, `<x>`

## Reviewed blocking allowances

| Reason | Why |
|---|---|
| `terminate` | shutdown |
"""


# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)


def _load(name, path):
    return _script_module.load(path, name)


import importlib.util as _gfe_util  # noqa: E402  private copy, never registered (PRIVATE_COPIES, tests/test_script_module_loads.py)
_gfe_spec = _gfe_util.spec_from_file_location("git_fixture_env", Path(__file__).resolve().parent / "git_fixture_env.py")
git_fixture_env = _gfe_util.module_from_spec(_gfe_spec)
_gfe_spec.loader.exec_module(git_fixture_env)
guardrails = _load("cmux_next_guardrails", SOURCE / "scripts/cmux-next/guardrails.py")

# rule id -> (target directory, text that adds it, the right pattern or its reviewed escape)
CASES = {
    "main-blocking": [
        (UI, "func load() -> Data? {\n    try? Data(contentsOf: url)\n}\n",
         "func load() async -> Data? {\n    await Task.detached { try? Data(blockingContentsOf: url) }.value\n}\n"),
        (UI, "func ready() -> Bool {\n    FileManager.checked.fileExists(atPath: path)\n}\n",
         "nonisolated func ready() -> Bool {\n    FileManager.checked.fileExists(atPath: path)\n}\n"),
        (SERVICE, "@MainActor func wait() {\n    semaphore.blockingWait()\n}\n",
         "func wait() {\n    semaphore.blockingWait()\n}\n"),
        (SERVICE, "func hop() {\n    DispatchQueue.main.sync { print(1) }\n}\n",
         "func hop() async {\n    await MainActor.run { print(1) }\n}\n"),
        (SERVICE, "func nap() {\n    Thread.sleep(forTimeInterval: 0.1)\n}\n",
         "func nap() {\n    // blocking-allow: test fixture for the escape\n    Thread.sleep(forTimeInterval: 0.1)\n}\n"),
        (UI, "func done() {\n    process.waitUntilExit()\n}\n",
         "func done() {\n    process.terminationHandler = { _ in }\n}\n"),
    ],
    "main-blocking ": [  # the same rule: cases the review found refused correct code
        (UI, "func load() async {\n    try await backoff.wait(owner: self)\n}\n", None),
        (UI, "func load() async {\n    let x = await waiter.wait(timeout: .now())\n}\n", None),
        (UI, "func load() {\n    ioQueue.async {\n        _ = FileManager.checked.fileExists(atPath: path)\n    }\n}\n", None),
        (UI, "func run() {\n    process.terminationHandler = { _ in\n        semaphore.blockingWait()\n    }\n}\n", None),
        (UI, "func watch() {\n    source.setEventHandler {\n        _ = try? Data(blockingContentsOf: url)\n    }\n}\n", None),
        # An unnamed thread is thread-doc's (name it, list it); its body is not main-blocking's.
        (UI, "func start() {\n    Thread {\n        _ = FileManager.checked.fileExists(atPath: path)\n    }.start()\n}\n",
         "thread-doc"),
        (UI, "func check() {\n    if ready {\n        _ = FileManager.checked.fileExists(atPath: path)\n    }\n}\n",
         "main-blocking"),
        (UI, "func save() {\n    try? data.write(to: url)\n}\n", "main-blocking"),
        # Openers that run their body on main are judged in any target; other closures are not.
        (SERVICE, "func f() {\n    DispatchQueue.main.async {\n        _ = FileManager.checked.fileExists(atPath: p)\n    }\n}\n",
         "main-blocking"),
        (SERVICE, "func f() async {\n    await MainActor.run {\n        semaphore.blockingWait()\n    }\n}\n", "main-blocking"),
        (SERVICE, "func f() {\n    Task { @MainActor in\n        _ = try? Data(blockingContentsOf: url)\n    }\n}\n",
         "main-blocking"),
        (UI, "var body: some View {\n    Button(\"Go\") {\n        _ = FileManager.checked.fileExists(atPath: p)\n    }\n}\n", None),
        (UI, "func f() {\n    let work = DispatchWorkItem {\n        semaphore.blockingWait()\n    }\n    queue.async(execute: work)\n}\n",
         None),
        (UI, "func f() {\n    let t = Thread {\n        semaphore.blockingWait()\n    }\n    t.name = \"cmux-next known thread\"\n}\n",
         None),
        # A header over several lines is a function or a condition, not a closure.
        (UI, "func load(\n    url: URL,\n    options: Int\n) async throws {\n    _ = FileManager.checked.fileExists(atPath: p)\n}\n",
         "main-blocking"),
        (UI, "func load<T>(_ t: T)\n    where T: Sendable {\n    semaphore.blockingWait()\n}\n", "main-blocking"),
        (UI, "func f() {\n    if ready,\n       let path {\n        _ = FileManager.checked.fileExists(atPath: path)\n    }\n}\n",
         "main-blocking"),
        (UI, "func f() {\n    guard let path,\n          ready else {\n        semaphore.blockingWait()\n        return\n    }\n}\n",
         "main-blocking"),
        (UI, "func f() {\n    while running,\n          ready {\n        semaphore.blockingWait()\n    }\n}\n", "main-blocking"),
        (UI, "var path: String {\n    _ = FileManager.checked.fileExists(atPath: p)\n    return p\n}\n", "main-blocking"),
    ],
    "raw-blocking": [
        (SERVICE, "func load() -> Data? {\n    try? Data(contentsOf: url)\n}\n",
         "func load() -> Data? {\n    try? Data(blockingContentsOf: url)\n}\n"),
        (SERVICE, "func gone() {\n    try? FileManager.default.removeItem(at: url)\n}\n",
         "func gone() {\n    try? FileManager.checked.removeItem(at: url)\n}\n"),
        (SERVICE, "func read() -> Int {\n    queue.sync { count }\n}\n",
         "func read() -> Int {\n    queue.blockingSync { count }\n}\n"),
        (SERVICE, "func w() {\n    _ = group.wait(timeout: .now() + 1)\n}\n",
         "func w() {\n    _ = group.blockingWait(timeout: .now() + 1)\n}\n"),
    ],
    "maybe-main-blocking ": [  # (PL-qos) a caller-isolated async function: a warning, never a refusal
        (SERVICE, "func run() async throws {\n    try process.blockingRun()\n}\n", None),
    ],
    "raw-blocking ": [
        (SERVICE, "func start() {\n    _ = posix_spawn(&pid, path, nil, nil, argv, envp)\n}\n", "raw-blocking"),
        (SERVICE, "func start() {\n    _ = blockingPosixSpawn(&pid, path, nil, nil, argv, envp)\n}\n", None),
        (UI, "func start() throws {\n    try process.blockingRun()\n}\n", "main-blocking"),
        (SERVICE, "func save() {\n    try? data.write(to: url)\n}\n", "raw-blocking"),
        (SERVICE, "func save() {\n    try? data.blockingWrite(to: url)\n}\n", None),
        (SERVICE, "func load() async {\n    try await backoff.wait(owner: self)\n}\n", None),
    ],
    "thread-doc ": [
        (SERVICE, 'let q = DispatchQueue(label: "com.cmuxterm.next.prose-only")\n', "thread-doc"),
        (SERVICE, 'let q = DispatchQueue(label: "anything-at-all")\n', "thread-doc"),
        (SERVICE, "let q = DispatchQueue(label: label, qos: .utility)\n", None),
        (SERVICE, "extension Thread {\n    var isWorker: Bool { false }\n}\n", None),
        (SERVICE, "func f(_ thread: Thread) {}\n", None),
        (SERVICE, "final class Worker: Thread {\n    override func main() {}\n}\n", None),
        (SERVICE, "func make() -> Thread {\n    current\n}\n", None),
        (SERVICE, "var worker: Thread {\n    current\n}\n", None),
        (SERVICE, "func start() {\n    let t = Thread { work() }\n    t.start()\n}\n", "thread-doc"),
        (SERVICE, "func start() {\n    run(Thread { work() })\n}\n", "thread-doc"),
    ],
    "thread-doc": [
        (SERVICE, 'let q = DispatchQueue(label: "com.cmuxterm.next.unknown")\n',
         'let q = DispatchQueue(label: "com.cmuxterm.next.known")\n'),
        (SERVICE, 'let q = DispatchQueue(label: "com.cmuxterm.next.daemon.exit.\\(pid)", qos: .utility)\n',
         'let q = DispatchQueue(label: "com.cmuxterm.next.daemon.exit.\\(pid)", qos: .utility)\n'),
        (SERVICE, 'func start() {\n    let t = Thread { work() }\n    t.name = "cmux-next mystery"\n    t.start()\n}\n',
         'func start() {\n    let t = Thread { work() }\n    t.name = "cmux-next known thread"\n    t.start()\n}\n'),
        (SEAMS, "extension BlockingAllowance {\n    static let launch = BlockingAllowance(reviewed: \"launch\")\n}\n",
         "extension BlockingAllowance {\n    static let terminate = BlockingAllowance(reviewed: \"terminate\")\n}\n"),
    ],
}
# The second thread-doc case is listed (an interpolated label against `<pid>`): its "bad" text is not debt.
LISTED = {("thread-doc", 1)}


class BlockingRuleTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-guardrails-blocking-")
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.repo = root / "repository"
        config = root / "gitconfig"
        config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(config), HOME=str(root))
        git_fixture_env.without_auto_maintenance(self.env)
        self.repo.mkdir()
        self.git("init", "--quiet", "--initial-branch=feat-cmux-next")
        self.write(f"{PKG}/Package.swift", MANIFEST)
        self.write("plans/cmux-next/threading-model.md", DOC)
        self.write(f"{UI}/Old.swift", "func old() -> Data? {\n    try? Data(contentsOf: url)\n}\n")  # base debt
        self.commit("base")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env, text=True, capture_output=True, check=True)

    def write(self, relative, text):
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "-m", message)

    def refused_ids(self):
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            refusals, warnings = guardrails.check(self.repo, self.base, "HEAD")
        finally:
            os.environ.update(saved)
        self.assertEqual([w for w in warnings if w[0] == "guardrails"], [], "a blocking rule failed open")
        return [r.id for r, _ in refusals]

    def push(self, directory, text):
        self.git("reset", "--quiet", "--hard", self.base)
        self.write(f"{directory}/Added.swift", text)
        self.commit("adds")
        return self.refused_ids()

    def test_each_rule_refuses_what_a_push_adds_and_passes_the_right_pattern(self):
        for rule, cases in CASES.items():
            if rule.endswith(" "):  # (directory, text, the one rule it must trip or None) cases
                for number, (directory, text, expected) in enumerate(cases):
                    with self.subTest(rule=rule, case=number):
                        ids = [i for i in self.push(directory, text) if i in ("main-blocking", "raw-blocking", "thread-doc")]
                        self.assertEqual(ids, [expected] if expected else [], text)
                continue
            for number, (directory, bad, good) in enumerate(cases):
                with self.subTest(rule=rule, case=number):
                    if (rule, number) in LISTED:
                        self.assertNotIn(rule, self.push(directory, bad))
                    else:
                        self.assertIn(rule, self.push(directory, bad), f"{rule} case {number} not refused")
                    self.assertNotIn(rule, self.push(directory, good), f"{rule} case {number}: right pattern refused")

    def test_a_caller_isolated_async_function_warns_and_never_refuses(self):
        cases = {
            "func run() async throws {\n    try process.blockingRun()\n}\n": True,
            "@concurrent func run() async throws {\n    try process.blockingRun()\n}\n": False,
            "nonisolated func run() async throws {\n    try process.blockingRun()\n}\n": False,
            "actor Runner {\n    func run() async throws {\n        try process.blockingRun()\n    }\n}\n": False,
            "func run() throws {\n    try process.blockingRun()\n}\n": False,
        }
        for text, warns in cases.items():
            with self.subTest(text=text):
                self.git("reset", "--quiet", "--hard", self.base)
                self.write(f"{SERVICE}/Added.swift", text)
                self.commit("adds")
                saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
                try:
                    refusals, warnings = guardrails.check(self.repo, self.base, "HEAD")
                finally:
                    os.environ.update(saved)
                self.assertNotIn("maybe-main-blocking", [r.id for r, _ in refusals])
                self.assertEqual(any(kind == "maybe-main-blocking" for kind, _ in warnings), warns)

    def test_a_blocking_call_on_main_is_reported_once_not_also_as_raw(self):
        ids = self.push(UI, "func load() -> Data? {\n    try? Data(contentsOf: url)\n}\n")
        self.assertIn("main-blocking", ids)
        self.assertNotIn("raw-blocking", ids)

    def test_base_debt_and_the_seams_never_count(self):
        self.write(f"{UI}/Other.swift", "let x = 1\n")
        self.write(f"{SEAMS}/Data+Blocking.swift", "func seam() {\n    _ = try? Data(contentsOf: url)\n    semaphore.wait()\n}\n")
        self.write(f"{PKG}/Sources/CmuxNextCompat/Mutex.swift", "func lock() {\n    queue.sync { }\n}\n")
        self.commit("edits elsewhere and adds seams")
        self.assertEqual(self.refused_ids(), [])

    def test_sites_counts_the_whole_tree_base_debt_included(self):
        # #25852: `guardrails.py --sites main-blocking` is the debt count a slice of work pays down.
        self.write(f"{UI}/Added.swift", "func save() {\n    try? data.write(to: url)\n}\n")
        self.write(f"{SERVICE}/Fine.swift", "func save() {\n    try? data.blockingWrite(to: url)\n}\n")
        self.commit("adds one more")
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            sites = guardrails.tree_sites(self.repo, "HEAD", "main-blocking")
            at_base = guardrails.tree_sites(self.repo, self.base, "main-blocking")
        finally:
            os.environ.update(saved)
        self.assertEqual(sites, [f"{UI}/Added.swift:2: try? data.write(to: url)",
                                 f"{UI}/Old.swift:2: try? Data(contentsOf: url)"])
        self.assertEqual(at_base, [f"{UI}/Old.swift:2: try? Data(contentsOf: url)"])

    def test_sites_fails_closed_when_the_rule_does_not_run(self):
        # A count that silently left a crashed rule out would read as debt paid down (REVIEW.md "Fail closed").
        def crash(files, moved):
            raise RuntimeError("matcher bug")
        rules = [dataclasses.replace(r, find=crash) if r.id == "main-blocking" else r for r in guardrails.RULES]
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            with mock.patch.object(guardrails, "RULES", rules), self.assertRaises(SystemExit) as raised:
                guardrails.tree_sites(self.repo, "HEAD", "main-blocking")
        finally:
            os.environ.update(saved)
        self.assertIn("guardrails --sites: no count", str(raised.exception))
        self.assertIn("rule main-blocking failed", str(raised.exception))

    def sites_with(self, target, **patch):
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            with mock.patch.object(guardrails, target, **patch):
                return guardrails.tree_sites(self.repo, "HEAD", "main-blocking")
        finally:
            os.environ.update(saved)

    def test_sites_fails_closed_when_the_diff_cannot_be_read(self):
        with self.assertRaises(SystemExit) as raised:
            self.sites_with("parse_diff", return_value={})
        self.assertIn("guardrails --sites: no count", str(raised.exception))
        self.assertIn("could not read", str(raised.exception))

    def test_sites_fails_closed_when_the_diff_stops_partway(self):
        # A partial clone's blob fetch can fail mid-diff: git prints some files, then exits 128.
        real = guardrails.subprocess.Popen
        def dies_partway(cmd, *args, **kwargs):
            if cmd[:1] == ["git"] and "-U0" in cmd:
                cmd = ["sh", "-c", '"$@"; exit 128', "sh", *cmd]
            return real(cmd, *args, **kwargs)
        with mock.patch.object(guardrails.subprocess, "Popen", dies_partway), \
                self.assertRaises(SystemExit) as raised:
            self.sites_with("RULES", new=guardrails.RULES)
        self.assertIn("guardrails --sites: no count", str(raised.exception))
        self.assertIn("git diff exited 128", str(raised.exception))

    def test_sites_sorts_lines_by_number(self):
        # Line 2 before line 11 (a string sort would put "11" first).
        self.write(f"{UI}/Old.swift", "func load() {\n    try? Data(contentsOf: url)\n" + "\n" * 8
                   + "    try? Data(contentsOf: url)\n}\n")
        self.commit("a second old site at line 11")
        sites = self.sites_with("RULES", new=guardrails.RULES)
        self.assertEqual([s.split(":")[1] for s in sites], ["2", "11"])

    def test_sites_refuses_other_modes(self):
        for extra in (["--base", "HEAD"], ["--list"], ["--main-thread-counts"]):
            with self.subTest(extra=extra), self.assertRaises(SystemExit) as raised, \
                    mock.patch("sys.stderr", new_callable=io.StringIO) as stderr:
                guardrails.main(["--sites", "main-blocking", *extra])
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("--sites judges HEAD's whole tree", stderr.getvalue())

    def test_sites_fails_closed_when_the_generic_signature_context_fails(self):
        with self.assertRaises(SystemExit) as raised:
            self.sites_with("generic_signature_context", side_effect=RuntimeError("context bug"))
        self.assertIn("generic-signature context", str(raised.exception))

    def test_sites_still_counts_when_only_another_rule_fails(self):
        # maybe-main-blocking's id ends with main-blocking: its failure must not void the main-blocking count.
        def crash(files, moved):
            raise RuntimeError("matcher bug")
        rules = [dataclasses.replace(r, find=crash) if r.id == "maybe-main-blocking" else r for r in guardrails.RULES]
        self.assertEqual(self.sites_with("RULES", new=rules), [f"{UI}/Old.swift:2: try? Data(contentsOf: url)"])

    def test_a_missing_doc_fails_thread_doc_open_and_keeps_the_others(self):
        self.git("rm", "--quiet", "plans/cmux-next/threading-model.md")
        self.write(f"{SERVICE}/Added.swift", 'let q = DispatchQueue(label: "x")\nfunc f() { Thread.sleep(forTimeInterval: 1) }\n')
        self.commit("drops the doc")
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            refusals, warnings = guardrails.check(self.repo, self.base, "HEAD")
        finally:
            os.environ.update(saved)
        self.assertIn("main-blocking", [r.id for r, _ in refusals])
        self.assertTrue(any(kind == "guardrails" and "thread-doc" in text for kind, text in warnings))

    def test_a_merge_judges_each_range_by_its_own_threading_doc(self):
        """check_own measures a merge's ranges at once on two threads. Each must judge thread-doc by the doc at its
        own head: here the earlier range's doc (without the new label) loads after HEAD's and before HEAD's rules
        run. A shared copy of the doc refused HEAD's listed thread (#30169, 5eb80dfa4a0: 1 run in 6)."""
        self.write(f"{SERVICE}/Other.swift", "let other = 1\n")
        self.commit("the branch's earlier push: its doc does not list the new thread")
        before = self.git("rev-parse", "HEAD").stdout.strip()
        self.write("plans/cmux-next/threading-model.md", DOC.replace("`<x>`", "`cmux-next fresh thread`, `<x>`"))
        self.write(f"{SERVICE}/Added.swift",
                   'func start() {\n    let t = Thread { work() }\n    t.name = "cmux-next fresh thread"\n    t.start()\n}\n')
        self.commit("adds a thread and lists it")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        head_loaded, before_loaded = threading.Event(), threading.Event()
        load = guardrails.load_blocking_context

        def interleaved(texts, rev):
            if rev == before:
                head_loaded.wait(10)
                load(texts, rev)
                before_loaded.set()
            else:
                load(texts, rev)
                head_loaded.set()
                before_loaded.wait(10)

        guardrails.load_blocking_context = interleaved
        self.addCleanup(setattr, guardrails, "load_blocking_context", load)
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            refusals, warnings = guardrails.check_own(self.repo, self.base, head, [(self.base, before)])
        finally:
            os.environ.update(saved)
        self.assertTrue(head_loaded.is_set() and before_loaded.is_set(), "the two ranges did not interleave")
        self.assertEqual([w for w in warnings if w[0] == "guardrails"], [])
        self.assertNotIn("thread-doc", [r.id for r, _ in refusals])

    def test_the_blocking_rules_stay_fast_on_a_large_keyword_heavy_push(self):
        """60,000 added lines in main-actor code, a third of them blocking calls (no escape, so every one goes
        through the main-actor scope and the closure walk, and is refused): the three rules' CPU time stays
        under 1 s."""
        body = "".join(f"func f{i}() {{\n    if ready {{\n        _ = FileManager.checked.fileExists(atPath: p{i})\n    }}\n}}\n"
                       for i in range(600))
        changes = []
        for index in range(20):
            path = f"{UI}/Big{index}.swift"
            lines = body.split("\n")
            changes.append(guardrails.FileChange(path, lines, [guardrails.Added(path, n + 1, t) for n, t in enumerate(lines)]))
        guardrails.RUN_CONTEXT.values = {"threading_doc": DOC, "manifest": MANIFEST}
        started = time.process_time()
        hits = {rule.id: rule.find(changes, collections.Counter()) for rule in guardrails.BLOCKING_RULES}
        elapsed = time.process_time() - started
        self.assertEqual(len(hits["main-blocking"]), 20 * 600)  # the scope and closure checks really ran
        self.assertLess(elapsed, 1.0)


# main-hop (cmux-ad m35 item 3): a direct main-actor hop in a UI target, against the scheduler's entry points.
OLD_HOP = "func old() {\n    Task { @MainActor in self.refresh() }\n}\n"
HOPS = [
    "func f() {\n    Task { @MainActor in self.refresh() }\n}\n",
    "func f() {\n    Task { @MainActor [weak self] in\n        self?.refresh()\n    }\n}\n",
    "func f() {\n    Task(priority: .userInitiated) { @MainActor in self.refresh() }\n}\n",
    "func f() async {\n    await MainActor.run { self.refresh() }\n}\n",
    "nonisolated func f() async {\n    await MainActor.run {\n        self.refresh()\n    }\n}\n",
]
SCHEDULED = [
    "func f() {\n    frames.enqueue { self.refresh() }\n}\n",
    "func f() {\n    MainDelivery().run { self.refresh() }\n}\n",
    "func f() {\n    AfterFrameCommit().run { [weak self] in self?.refresh() }\n}\n",
    "func f() async {\n    await model.refresh()\n}\n",
    "func f() {\n    // Task { @MainActor in self.refresh() } was here: a comment is no hop\n    frames.enqueue { self.refresh() }\n}\n",
    'func f() {\n    log("Task { @MainActor in")\n}\n',
]


class MainHopRuleTests(unittest.TestCase):
    setUp, git, write, commit = BlockingRuleTests.setUp, BlockingRuleTests.git, BlockingRuleTests.write, BlockingRuleTests.commit
    push, refused_ids = BlockingRuleTests.push, BlockingRuleTests.refused_ids

    def main_hops(self):
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            refusals, warnings = guardrails.check(self.repo, self.base, "HEAD")
        finally:
            os.environ.update(saved)
        self.assertEqual([w for w in warnings if w[0] == "guardrails"], [], "a rule failed open")
        return [h.text.strip() for r, hits in refusals if r.id == "main-hop" for h in hits]

    def rebase_with_old_hop(self):
        self.write(f"{UI}/OldHop.swift", OLD_HOP)
        self.commit("an old hop")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()

    def test_a_new_direct_hop_in_an_added_line_of_a_ui_target_is_refused(self):
        for text in HOPS:
            with self.subTest(text=text):
                self.push(UI, text)
                self.assertEqual(len(self.main_hops()), 1, text)

    def test_the_scheduler_path_passes(self):
        for text in SCHEDULED:
            with self.subTest(text=text):
                self.push(UI, text)
                self.assertEqual(self.main_hops(), [], text)

    def test_a_target_that_is_not_main_actor_by_default_is_not_judged(self):
        self.push(SERVICE, HOPS[0])
        self.assertEqual(self.main_hops(), [])

    def test_a_target_with_no_swift_settings_never_takes_the_next_targets_settings(self):
        """Each target is read from its own call (check-concurrency.sh's swift_scope.package_targets): a target
        with no swiftSettings is nonisolated, and the uiSwiftSettings target after it stays a UI target. The
        regex read gave the first one the second one's settings (CmuxNextMallocZone took CmuxNextHome's, so
        Home's hops were never judged)."""
        plain = f"{PKG}/Sources/CmuxNextPlain"
        self.write(f"{PKG}/Package.swift", MANIFEST.replace(
            "    .target(\n        name: \"CmuxNextUIKit\",",
            "    .target(name: \"CmuxNextPlain\"),\n    .target(\n        name: \"CmuxNextUIKit\","))
        self.commit("a target with no settings before the UI target")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()
        self.push(UI, HOPS[0])
        self.assertEqual(len(self.main_hops()), 1)
        self.push(plain, HOPS[0])
        self.assertEqual(self.main_hops(), [])

    def test_an_existing_hop_is_not_refused_when_the_push_edits_around_or_moves_it(self):
        self.rebase_with_old_hop()
        self.write(f"{UI}/OldHop.swift", "// a new comment\n" + OLD_HOP + "func other() {}\n")
        self.commit("edits around the old hop")
        self.assertEqual(self.main_hops(), [])
        self.git("reset", "--quiet", "--hard", self.base)
        self.git("mv", f"{UI}/OldHop.swift", f"{UI}/Moved.swift")
        self.commit("moves the old hop")
        self.assertEqual(self.main_hops(), [])

    def test_editing_an_old_hop_adds_none_but_a_second_hop_in_the_same_file_is_refused(self):
        self.rebase_with_old_hop()
        self.write(f"{UI}/OldHop.swift", OLD_HOP.replace("self.refresh()", "self.reload()"))
        self.commit("edits the old hop's line")
        self.assertEqual(self.main_hops(), [])
        self.write(f"{UI}/OldHop.swift", OLD_HOP + "func g() {\n    Task { @MainActor in self.again() }\n}\n")
        self.commit("adds a second hop")
        self.assertEqual(self.main_hops(), ["Task { @MainActor in self.again() }"])

    def test_the_reviewed_escape_passes_and_removing_it_is_new_debt(self):
        escaped = ("func f() {\n    // main-hop-allow: NSSavePanel's completion runs once per click; the body sets one flag\n"
                   "    Task { @MainActor in self.refresh() }\n}\n")
        self.push(UI, escaped)
        self.assertEqual(self.main_hops(), [])
        self.write(f"{UI}/Escaped.swift", escaped)
        self.commit("an escaped hop")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()
        self.write(f"{UI}/Escaped.swift", escaped.replace(
            "    // main-hop-allow: NSSavePanel's completion runs once per click; the body sets one flag\n", ""))
        self.commit("drops the escape")
        self.assertEqual(self.main_hops(), ["Task { @MainActor in self.refresh() }"])

    def test_raw_blocking_calls_in_a_ui_target_are_refused_and_the_checked_seam_passes(self):
        """The ratchet's other half is the existing main-blocking / raw-blocking pair: a raw call added in a UI
        target is refused (in main-actor code as main-blocking, in a closure as raw-blocking), its checked seam
        off main passes."""
        self.assertIn("main-blocking", self.push(UI, "func load() -> Data? {\n    try? Data(contentsOf: url)\n}\n"))
        self.assertIn("raw-blocking", self.push(
            UI, "func load() {\n    queue.async {\n        _ = try? Data(contentsOf: url)\n    }\n}\n"))
        self.assertEqual(self.push(
            UI, "func load() {\n    queue.async {\n        _ = try? Data(blockingContentsOf: url)\n    }\n}\n"), [])

    def test_the_counts_see_hops_scheduler_entries_and_blocking_calls(self):
        self.write(f"{UI}/Counted.swift", HOPS[0] + SCHEDULED[0].replace("func f", "func g")
                   + "func h() {\n    // main-hop-allow: test fixture\n    Task { @MainActor in self.x() }\n}\n")
        self.write(f"{SERVICE}/Counted.swift", HOPS[3])
        self.commit("counted")
        saved = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("GIT_")}
        try:
            counts = guardrails.main_thread_counts(self.repo, "HEAD")
        finally:
            os.environ.update(saved)
        ui, every = counts["ui_targets"], counts["all_sources"]
        self.assertEqual((ui["main_hops"]["lines"], ui["main_hops_escaped"]["lines"], ui["scheduler_entries"]["lines"]),
                         (1, 1, 1))
        self.assertEqual(every["main_hops"], {"lines": 2, "files": 2})
        self.assertEqual(ui["raw_blocking"], {"lines": 1, "files": 1})  # the base's Old.swift


if __name__ == "__main__":
    unittest.main()
