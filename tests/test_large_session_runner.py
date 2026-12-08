#!/usr/bin/env python3
"""large-session-run-here.sh: the parts that decide without an app or a Mac mini (its functions, sourced).

Three things a person relies on and nothing else checks: which processes count as somebody else's work beside a timed
side (a look), what a side does when such work shows up (stopped, run again, then kept and marked contaminated, its
record written), and the line of callers that wait for the Mac (first come, first served).
"""

from __future__ import annotations

import json, os, signal, subprocess, sys, tempfile, time, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts", "cmux-next", "large-session-run-here.sh")


def text_of(*path) -> str:
    with open(os.path.join(*path)) as handle:
        return handle.read()


def shell(body: str, env: dict, timeout: float = 120) -> subprocess.CompletedProcess:
    """`body` in a bash that has sourced the runner's functions (LARGE_SESSION_LIB=1: nothing of it runs)."""
    full = dict(os.environ, LARGE_SESSION_LIB="1", SCRIPT=SCRIPT, LARGE_SESSION_WATCH_UIDS="", LARGE_SESSION_WATCH_TREES="")
    full.update({k: str(v) for k, v in env.items()})
    return subprocess.run(["bash", "-c", 'source "$SCRIPT"\n' + body], env=full, capture_output=True, text=True, timeout=timeout)


class Look(unittest.TestCase):
    """look_for_load on a fixed process table (a `ps` of our own first on PATH)."""

    APP = "/Users/x/apps/cmux DEV t1.app"
    # The last line is a real program on purpose: a look must never run what it reads.
    TABLE = [  # pid, parent, CPU, executable, arguments
        (200, 1, 55.0, APP + "/Contents/MacOS/cmux", ""),
        (201, 200, 130.0, APP + "/Contents/Frameworks/cmux Helper (Renderer).app/Contents/MacOS/cmux Helper (Renderer)", "--type=renderer"),
        (210, 1, 30.0, APP + "/Contents/Resources/bin/acpmux", "daemon"),
        (300, 1, 40.0, "cmux-holder", "--socket /tmp/cmux-hd-501/99b3.sock --owner com.cmuxterm.app.debug.t1:t1@200"),
        (301, 300, 60.0, "top", "-o cpu -s 2"),
        (400, 77, 0.2, "/opt/homebrew/bin/python3", "scripts/cmux-next/split-spring-terminal.py"),
        (401, 400, 90.0, "/Users/x/.cargo/bin/cargo", "build --release"),
        (402, 401, 95.0, "/Users/x/.rustup/toolchains/stable/bin/rustc", "--crate-name mock"),
        (500, 1, 80.0, "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild", "-scheme cmux"),
        (501, 500, 99.0, "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend", "-c"),
        (502, 500, 3.0, "/usr/bin/clang", "-c a.c"),
        (503, 500, 77.0, "(swift-frontend)", ""),
        (600, 1, 45.0, "/Library/Developer/CoreSimulator/Volumes/iOS/launchd_sim", ""),
        (601, 1, 19.0, "/usr/bin/something", ""),
        (602, 1, 35.0, "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", "-daemon"),
        (603, 1, 25.0, "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent", ""),
        (604, 1, 70.0, "/Users/runner/actions-runner/bin/Runner.Worker", "spawnclient"),
        (605, 1, 33.0, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", ""),
    ]

    def look(self, *arguments, env=None):
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, "comm"), "w") as handle:
                handle.writelines(f"{pid} {parent} {cpu} {exe}\n" for pid, parent, cpu, exe, _ in self.TABLE)
            with open(os.path.join(tmp, "args"), "w") as handle:
                handle.writelines(f"{pid} {exe} {args}\n" for pid, _, _, exe, args in self.TABLE)
            fake = os.path.join(tmp, "bin")
            os.makedirs(fake)
            with open(os.path.join(fake, "ps"), "w") as handle:
                handle.write(f'#!/bin/bash\ncase "$*" in *command=*) cat "{tmp}/args" ;; *) cat "{tmp}/comm" ;; esac\n')
            os.chmod(os.path.join(fake, "ps"), 0o755)
            done = shell("look_for_load " + " ".join(f"'{a}'" for a in arguments), dict(env or {}, PATH=fake + os.pathsep + os.environ["PATH"]))
        self.assertEqual(done.returncode, 0, done.stderr)
        return sorted(line.split(" ", 3) for line in done.stdout.splitlines())

    def test_the_benchmarks_own_processes_are_never_somebodys_work(self):
        seen = self.look("400", self.APP, "t1")
        self.assertEqual([(row[0], row[1], row[3]) for row in seen],
                         [("build", "500", "xcodebuild"), ("build", "501", "swift-frontend"), ("build", "503", "swift-frontend"), ("load", "600", "launchd_sim"),
                          ("load", "604", "Runner.Worker")])

    def test_without_a_suite_its_cargo_build_is_a_build_like_any_other(self):
        names = [row[3] for row in self.look("0", self.APP, "t1")]
        self.assertIn("cargo", names)
        self.assertIn("rustc", names)

    def test_with_no_app_named_its_processes_are_load(self):
        names = [row[3] for row in self.look("400", "", "") if row[0] == "load"]
        self.assertIn("cmux", names)   # nothing says whose it is: before a side starts, a running app is somebody's
        self.assertIn("top", names)

    def test_the_floor_is_a_setting(self):
        names = [row[3] for row in self.look("400", self.APP, "t1", env={"LARGE_SESSION_LOAD_CPU": "10"})]
        self.assertIn("something", names)


class Rows(unittest.TestCase):
    def test_a_process_busy_in_looks_in_a_row_is_counted_per_pid(self):
        with tempfile.TemporaryDirectory() as tmp:
            body = ('printf "load 7 30%% a\\nload 8 40%% b\\nbuild 9 50%% clang\\n" | load_streak "$S"\n'
                    'printf "load 8 41%% b\\n" | load_streak "$S"\n'
                    'printf "load 7 41%% a\\n" | load_streak "$S"\n'
                    'printf "" | load_streak "$S"\n')
            done = shell(body, {"S": os.path.join(tmp, "rows")})
        self.assertEqual(done.stdout.split(), ["1", "2", "1", "0"], done.stderr)


class Quiet(unittest.TestCase):
    """Quiet before a side is judged by the rule that stops one: a build, or one process busy in looks in a row."""

    def quiet(self, looks: list, **env):
        with tempfile.TemporaryDirectory() as tmp:
            for n, lines in enumerate(looks, 1):
                with open(os.path.join(tmp, f"look-{n}"), "w") as handle:
                    handle.write("".join(line + "\n" for line in lines))
            body = ('look_for_load() { local n=$(( $(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/n"; cat "$T/look-$n" 2>/dev/null || true; }\n'
                    'heavy_builds() { look_for_load | sed -n "s/^build //p"; }\n'
                    'if seen="$(quiet_pair "$T/rows")"; then echo "quiet after $(cat "$T/n") looks"; else echo "busy: $seen"; fi\n')
            done = shell(body, dict({"T": tmp, "LARGE_SESSION_LOOK_SECONDS": "0"}, **env))
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def test_processes_busy_in_one_look_each_leave_the_mac_quiet(self):
        self.assertEqual(self.quiet([["load 7 27.1% top", "load 8 39.7% ps"], ["load 9 53.1% Python"]]), "quiet after 2 looks")

    def test_one_process_busy_in_both_looks_does_not(self):
        self.assertEqual(self.quiet([["load 7 27% top", "load 8 30% sim"], ["load 8 31% sim"]]), "busy: load 8 31% sim")

    def test_a_build_in_one_look_is_enough(self):
        self.assertEqual(self.quiet([["build 5 40% swift-frontend", "load 7 27% top"]]), "busy: build 5 40% swift-frontend")
        self.assertEqual(self.quiet([[], ["build 5 40% clang"]]), "busy: build 5 40% clang")

    def test_for_builds_alone_other_processes_are_not_asked_about(self):
        self.assertEqual(self.quiet([["load 8 30% sim"], ["load 8 31% sim"]], LARGE_SESSION_VOID="builds"), "quiet after 2 looks")
        self.assertEqual(self.quiet([["load 8 30% sim", "build 5 9% ld"]], LARGE_SESSION_VOID="builds"), "busy: build 5 9% ld")

    def test_the_number_of_looks_is_the_setting_that_stops_a_side(self):
        looks = [["load 8 30% sim"], ["load 8 31% sim"], ["load 8 32% sim"]]
        self.assertEqual(self.quiet(looks, LARGE_SESSION_VOID_LOOKS="3"), "busy: load 8 32% sim")
        self.assertEqual(self.quiet(looks[:2] + [[]], LARGE_SESSION_VOID_LOOKS="3"), "quiet after 3 looks")


class Follow(unittest.TestCase):
    """The follower of a run calls it lost only when launchd did not run the job in looks in a row."""

    def follow(self, running: str, looks: int = 3):
        with tempfile.TemporaryDirectory() as tmp:
            # job_running: the Nth call answers by the Nth letter of RUNNING (y or n; past its end: n). At the call
            # the letter `x` stands for, the job writes its exit code and is gone.
            body = ('mkdir -p "$T/run"\n'
                    'job_running() { local n=$(( $(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/n"; local c="${RUNNING:$((n - 1)):1}"\n'
                    '  if [[ "$c" == x ]]; then echo 7 > "$T/run/exit"; return 1; fi; [[ "$c" == y ]]; }\n'
                    'sleep() { :; }\n'
                    'if ( follow "$T/run" ); then code=0; else code=$?; fi\n'  # inside an if: the sourced script runs under set -e
                    'echo "code=$code exit=$(cat "$T/run/exit") calls=$(cat "$T/n")"\n')
            done = shell(body, {"T": tmp, "RUNNING": running, "LARGE_SESSION_LOST_LOOKS": str(looks)})
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip().splitlines()[-1]

    def test_a_job_launchd_has_not_started_yet_is_not_lost(self):
        self.assertEqual(self.follow("nnyyyx"), "code=7 exit=7 calls=6")

    def test_a_job_gone_for_looks_in_a_row_is_lost(self):
        self.assertEqual(self.follow("yynnn"), "code=1 exit=lost: the job ended without an exit code calls=5")

    def test_one_missed_look_between_running_ones_does_not_count(self):
        self.assertEqual(self.follow("ynnynnyx"), "code=7 exit=7 calls=8")


SIDE = r'''
RUN="$TMP/run"; mkdir -p "$RUN"
runs=1 loaded_ok="${LOADED_OK:-0}" code=0 harness="$TMP" bench_pid="" app_running="" measure_lock_mine=0
bench_args=()
start_bench() {
  echo start >> "$RUN/starts"
  # WRITES: a file somebody's builder writes a second into the first try (and never again).
  if [[ -n "${WRITES:-}" && "$(wc -l < "$RUN/starts" | tr -d ' ')" == 1 ]]; then ( sleep 1; echo more >> "$WRITES" ) & fi
  # LOADS: a label launchd loads again a second into the first try (and keeps).
  if [[ -n "${LOADS:-}" && "$(wc -l < "$RUN/starts" | tr -d ' ')" == 1 ]]; then ( sleep 1; echo "$LOADS" >> "$TMP/loaded" ) & fi
  ( sleep "$BENCH_SECONDS"; echo '{"verdict": "pass"}' > "$2/report.json" ) > "$2/bench.log" 2>&1 &
  bench_pid=$!
}
end_app() { echo "ended" >> "$RUN/ended"; }
heavy_builds() { :; }
busy_now() { :; }
quiet_pair() { :; }
wait_quiet() { echo "$*" >> "$RUN/waits"; return "${QUIET_RC:-0}"; }
# What a look sees: the lines of $TMP/look-<try>-<look> when that file is there, else of $TMP/look-<try>, else nothing.
look_for_load() {
  local try n
  try="$(wc -l < "$RUN/starts" | tr -d ' ')"
  n=$(( $(cat "$RUN/looks" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$RUN/looks"
  cat "$TMP/look-$try-$n" 2>/dev/null || cat "$TMP/look-$try" 2>/dev/null || true
}
# What the watched accounts and trees used since the look before: the line `ACCOUNTS TREES` of
# $TMP/watched-<try>-<look> when that file is there, else of $TMP/watched-<try>.
watched_step() {
  local try n
  try="$(wc -l < "$RUN/starts" 2>/dev/null | tr -d ' ')"
  n="$(cat "$RUN/looks" 2>/dev/null || echo 0)"
  cat "$TMP/watched-${try:-0}-$n" 2>/dev/null || cat "$TMP/watched-${try:-0}" 2>/dev/null || echo "0 0"
}
# The simulators that are up: the lines of $TMP/sims-<try>-<look> when that file is there, else of $TMP/sims-base.
sims_now() {
  local try n
  try="$(wc -l < "$RUN/starts" 2>/dev/null | tr -d ' ')"
  n="$(cat "$RUN/looks" 2>/dev/null || echo 0)"
  cat "$TMP/sims-${try:-0}-$n" 2>/dev/null || cat "$TMP/sims-base" 2>/dev/null || true
}
# The labels launchd holds: the lines of $TMP/loaded.
label_loaded() { grep -qx -- "$1" "$TMP/loaded" 2>/dev/null; }
side_env=(${SIDE_ENV:-}) pair="${PAIR:-commits}" not_run=""
measure_side head 1 "$TMP/apps/cmux DEV t1.app" abc123abc123
echo "code=$code"
if [[ -n "$not_run" ]]; then echo "not_run=$not_run"; fi
'''


class Side(unittest.TestCase):
    """measure_side with a suite that sleeps and looks the test writes: stopped, run again, kept, recorded."""

    def side(self, looks: dict, seconds: float = 3, **env):
        tmp = tempfile.mkdtemp(prefix="ls-runner-")
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", tmp], check=False))
        for name, lines in looks.items():
            with open(os.path.join(tmp, name if name.startswith(("watched-", "sims-", "loaded")) else f"look-{name}"), "w") as handle:
                handle.write("\n".join(lines) + "\n")
        settings = {"TMP": tmp, "BENCH_SECONDS": seconds, "LARGE_SESSION_ROOT": os.path.join(tmp, "root"), "LARGE_SESSION_LOOK_SECONDS": 1,
                    "LARGE_SESSION_MEASURE_LOCK": os.path.join(tmp, "measure.lock"), "LARGE_SESSION_STOP_WAIT": 10}
        # The looks counter restarts with each try.
        body = SIDE.replace('echo start >> "$RUN/starts"', 'echo start >> "$RUN/starts"; rm -f "$RUN/looks"')
        done = shell(body, dict(settings, **env))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        run = os.path.join(tmp, "run")
        read = lambda *path: json.loads(text_of(run, *path))  # noqa: E731
        return done.stdout, run, read

    def test_a_quiet_side_is_kept_as_measured(self):
        out, run, read = self.side({})
        record = read("head-1", "report.json")["run_here"]
        self.assertIs(record["contaminated"], False)
        self.assertEqual((record["try"], record["voided_tries"], record["state"], record["build_looks"], record["load_looks"]), (1, [], "kept", 0, 0))
        self.assertGreaterEqual(record["looks"], 1)
        self.assertEqual(read("head-1", "side.json")["contaminated"], False)
        self.assertIn("quiet: head run 1", out)
        self.assertFalse(os.path.exists(os.path.join(run, "void", "head-1.try1")))
        self.assertIsNotNone(record["load_before"])

    def test_a_build_in_two_looks_in_a_row_stops_the_side_and_it_runs_again(self):
        out, run, read = self.side({"1": ["build 500 80.0% xcodebuild", "build 501 99.0% swift-frontend"]}, seconds=6)
        record = read("head-1", "report.json")["run_here"]
        self.assertIs(record["contaminated"], False)  # the try that is kept was quiet
        self.assertEqual(record["try"], 2)
        self.assertEqual(len(record["voided_tries"]), 1)
        self.assertEqual(record["voided_tries"][0]["builds_during"], ["swift-frontend", "xcodebuild"])
        self.assertEqual(record["voided_tries"][0]["build_looks_in_a_row"], 2)
        stopped = read("void", "head-1.try1", "side.json")
        self.assertEqual((stopped["state"], stopped["contaminated"]), ("voided", True))
        self.assertFalse(os.path.exists(os.path.join(run, "void", "head-1.try1", "report.json")))  # stopped before its end
        self.assertIn("VOID: head run 1, try 1", out)
        self.assertEqual(text_of(run, "waits").split(), ["soft"])  # it waited for quiet before the second try
        self.assertEqual(text_of(run, "ended").count("ended"), 2)  # the app was ended after both tries

    def test_after_two_retries_the_side_runs_to_its_end_and_is_kept_contaminated(self):
        build = ["build 500 80.0% xcodebuild"]
        out, run, read = self.side({"1": build, "2": build, "3": build}, seconds=4)
        record = read("head-1", "report.json")["run_here"]
        self.assertIs(record["contaminated"], True)
        self.assertEqual((record["try"], len(record["voided_tries"])), (3, 2))
        self.assertIn("somebody's build ran while it was timed", record["contaminated_why"])
        self.assertGreaterEqual(record["build_lines_during"], 2)
        self.assertIn("CONTAMINATED: head run 1 (try 3)", out)
        self.assertEqual(text_of(run, "starts").count("start"), 3)

    def test_one_busy_process_two_looks_in_a_row_voids_and_two_passing_ones_do_not(self):
        out, run, read = self.side({"1": ["load 600 45.0% launchd_sim"]}, seconds=6)
        self.assertIn("VOID: head run 1, try 1", out)
        self.assertEqual(read("head-1", "report.json")["run_here"]["voided_tries"][0]["load_during"]["launchd_sim"]["looks"], 2)
        # A different process in each look (a disk sweep, then a fetch): written down, never two looks in a row.
        out, run, read = self.side({"1-1": ["load 700 53.0% top"], "1-2": ["load 701 61.0% git"]}, seconds=4)
        record = read("head-1", "report.json")["run_here"]
        self.assertNotIn("VOID", out)
        self.assertIs(record["contaminated"], False)
        self.assertEqual((record["try"], record["load_looks"], record["load_looks_in_a_row"]), (1, 2, 1))
        self.assertEqual(sorted(record["load_during"]), ["git", "top"])

    def test_loaded_ok_stops_nothing_and_marks_the_side(self):
        out, run, read = self.side({"1": ["build 500 80.0% xcodebuild"]}, seconds=4, LOADED_OK=1)
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual((record["try"], record["contaminated"], record["loaded_ok"]), (1, True, True))
        self.assertNotIn("VOID", out)

    def test_builds_only_mode_writes_other_load_down_and_does_not_stop_for_it(self):
        out, run, read = self.side({"1": ["load 600 45.0% launchd_sim"]}, seconds=4, LARGE_SESSION_VOID="builds")
        record = read("head-1", "report.json")["run_here"]
        self.assertNotIn("VOID", out)
        self.assertEqual((record["try"], record["contaminated"]), (1, False))  # written down, not held against the side
        self.assertGreaterEqual(record["load_looks"], 2)
        self.assertIn("quiet: head run 1", out)

    def test_off_stops_nothing_and_still_marks_the_side(self):
        out, run, read = self.side({"1": ["load 600 45.0% launchd_sim"]}, seconds=4, LARGE_SESSION_VOID="off")
        record = read("head-1", "report.json")["run_here"]
        self.assertNotIn("VOID", out)
        self.assertEqual((record["try"], record["contaminated"]), (1, True))
        self.assertIn("CONTAMINATED: head run 1 (try 1)", out)

    def test_a_mac_that_never_got_quiet_is_timed_anyway_and_marked(self):
        build = ["build 500 80.0% xcodebuild"]
        out, run, read = self.side({"1": build, "2": build}, seconds=4, QUIET_RC=1)
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual((record["try"], record["contaminated"]), (2, True))  # the second try was not stopped: no quiet to wait for
        self.assertIn("not quiet when it started", record["contaminated_why"])

    def test_watched_accounts_at_work_void_the_side_and_it_runs_again(self):
        # Try 1: 1.5 CPU-seconds in each look of a second, far over 5 a minute; try 2: at rest.
        out, run, read = self.side({"watched-1": ["150 0"], "watched-2": ["2 0"]}, seconds=6, LARGE_SESSION_WATCH_UIDS="5101 5102",
                                   LARGE_SESSION_WATCH_AFTER=1, LARGE_SESSION_WATCH_SPAN=1)
        self.assertIn("VOID: head run 1, try 1", out)
        self.assertIn("CPU-seconds a minute by the watched accounts and trees over", out)
        self.assertIn("(the limit is 5)", out)
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual((record["try"], record["contaminated"], record["watched"]["over"]), (2, False, False))
        self.assertEqual(record["watched"]["accounts"], ["5101", "5102"])
        self.assertTrue(record["voided_tries"][0]["watched"]["over"])
        self.assertGreater(record["voided_tries"][0]["watched"]["judged"]["account_cpu_s_per_min"], 5)
        self.assertGreaterEqual(record["voided_tries"][0]["watched"]["judged"]["seconds"], 1)

    def test_watched_trees_at_work_on_every_try_leave_the_side_marked(self):
        out, run, read = self.side({"watched-1": ["0 90"], "watched-2": ["0 90"], "watched-3": ["0 90"]}, seconds=6, LARGE_SESSION_WATCH_TREES="Runner.Worker",
                                   LARGE_SESSION_WATCH_AFTER=1, LARGE_SESSION_WATCH_SPAN=1)
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual((record["try"], record["contaminated"], record["watched"]["over"]), (3, True, True))
        self.assertIn("the watched accounts and process trees were at work", record["contaminated_why"])
        self.assertIn("Runner.Worker", record["contaminated_why"])

    def test_the_record_says_where_the_limit_comes_from(self):
        why = "rest 4.8 CPU-seconds a minute (two 60 s windows: 5.56, 4.08), sigma 1.05, limit = rest + 3 sigma"
        out, run, read = self.side({}, LARGE_SESSION_WATCH_UIDS="5101", LARGE_SESSION_WATCH_CPU_PER_MIN="8", LARGE_SESSION_WATCH_WHY=why)
        watched = read("head-1", "report.json")["run_here"]["watched"]
        self.assertEqual((watched["limit_cpu_s_per_min"], watched["limit_why"]), (8.0, why))
        self.assertIsNone(self.side({})[2]("head-1", "side.json")["watched"]["limit_why"])

    def test_a_side_is_not_judged_by_them_before_a_minute_is_in(self):
        out, run, read = self.side({"watched-1": ["150 0"]}, seconds=3, LARGE_SESSION_WATCH_UIDS="5101")  # judged from 60 s in: never, here
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual((record["try"], record["watched"]["over"], record["contaminated"]), (1, False, False))
        self.assertGreater(record["watched"]["account_cpu_s"], 1)
        self.assertEqual(record["watched"]["judged"]["seconds"], 0)

    def test_what_they_use_while_the_app_launches_is_written_down_and_not_judged(self):
        # 4 CPU-seconds in each of the first two looks (the other sessions answer the app's launch), then at rest:
        # judged from 3 s in, over what came after.
        looks = {"watched-1-1": ["400 0"], "watched-1-2": ["400 0"], "watched-1": ["2 0"]}
        out, run, read = self.side(looks, seconds=8, LARGE_SESSION_WATCH_UIDS="5101", LARGE_SESSION_WATCH_AFTER=3, LARGE_SESSION_WATCH_SPAN=2)
        record = read("head-1", "report.json")["run_here"]
        self.assertNotIn("VOID", out)
        self.assertEqual((record["try"], record["watched"]["over"], record["contaminated"]), (1, False, False))
        self.assertGreater(record["watched"]["account_cpu_s"], 8)           # the whole side: written down
        self.assertLess(record["watched"]["judged"]["account_cpu_s"], 0.5)  # the judged stretch: at rest
        self.assertGreaterEqual(record["watched"]["judged"]["seconds"], 2)

    def test_a_simulator_that_boots_beside_a_side_voids_it_at_once(self):
        # One simulator is up from the start (it stays); in the second look of try 1 another one has booted.
        out, run, read = self.side({"sims-base": ["100"], "sims-1-2": ["100", "200"]}, seconds=5)
        self.assertIn("VOID: head run 1, try 1", out)
        self.assertIn("a simulator was booted on this Mac while it was timed (launchd_sim pid 200)", out)
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual((record["try"], record["contaminated"]), (2, False))
        self.assertEqual(record["voided_tries"][0]["simulators"], {"up_before": 1, "booted_during": 1, "booted": [{"look": 2, "pid": 200}]})
        stopped = read("void", "head-1.try1", "side.json")
        self.assertIn("a simulator was booted on this Mac while it was timed: 1 (launchd_sim pid 200, 2 s in)", stopped["contaminated_why"])
        # The kept try began with both up, and neither is new to it.
        self.assertEqual(record["simulators"]["booted_during"], 0)

    def test_simulators_that_were_up_all_along_void_nothing(self):
        out, run, read = self.side({"sims-base": ["100", "101", "102"]})
        record = read("head-1", "report.json")["run_here"]
        self.assertNotIn("VOID", out)
        self.assertEqual((record["contaminated"], record["simulators"]), (False, {"up_before": 3, "booted_during": 0, "booted": []}))

    def test_a_builders_file_written_beside_a_side_voids_it_and_the_record_says_which(self):
        log = os.path.join(tempfile.mkdtemp(prefix="ls-watch-"), "warm.log")
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", os.path.dirname(log)], check=False))
        with open(log, "w") as handle:
            handle.write("built\n")
        os.utime(log, (1_000_000, 1_000_000))
        # The stub suite of try 1 is the builder: it writes the file once, a second in.
        body_env = {"LARGE_SESSION_WATCH_FILES": log + " /nonexistent/warm.stamp", "WRITES": log}
        out, run, read = self.side({}, seconds=5, **body_env)
        self.assertIn("VOID: head run 1, try 1", out)
        self.assertIn(f"a background builder of this Mac wrote {log} while it was timed", out)
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual((record["try"], record["contaminated"]), (2, False))
        self.assertEqual(record["watched_files"], {"paths": [log, "/nonexistent/warm.stamp"], "written_during": []})
        self.assertEqual([w["path"] for w in record["voided_tries"][0]["watched_files"]["written_during"]], [log])
        self.assertIsInstance(record["disk"]["free_gib_before"], int)

    def test_what_was_seen_is_named_with_its_seconds_and_cores(self):
        both = ["build 500 80.0% xcodebuild [~/warm-builds]", "build 501 99.0% swift-frontend [~/warm-builds]", "build 502 150.0% swift-frontend [~/warm-builds]",
                "load 700 53.0% top"]
        out, run, read = self.side({"1": both}, seconds=3, LARGE_SESSION_VOID="off")
        record = read("head-1", "report.json")["run_here"]
        looks = record["looks"]
        self.assertEqual(record["build_during"]["swift-frontend [~/warm-builds]"], {"looks": looks, "seconds": looks, "max_cpu_pct": 150.0, "max_cores": 2.49})
        self.assertEqual(record["build_during"]["xcodebuild [~/warm-builds]"]["max_cores"], 0.8)
        self.assertEqual(record["load_during"]["top"], {"looks": looks, "seconds": looks, "max_cpu_pct": 53.0, "max_cores": 0.53})
        self.assertEqual(record["builds_during"], ["swift-frontend [~/warm-builds]", "xcodebuild [~/warm-builds]"])
        self.assertIn("swift-frontend [~/warm-builds]", record["contaminated_why"])

    def test_a_sides_switches_and_its_app_are_in_its_record(self):
        out, run, read = self.side({}, SIDE_ENV="CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO=1 CMUX_NEXT_SIDEBAR_SNAPSHOT_OFF_MAIN=0", PAIR="switch")
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual(record["env"], {"CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO": "1", "CMUX_NEXT_SIDEBAR_SNAPSHOT_OFF_MAIN": "0"})
        self.assertEqual(record["pair"], "switch")
        self.assertTrue(record["app"].endswith("/apps/cmux DEV t1.app"))
        plain = self.side({})[2]("head-1", "side.json")
        self.assertEqual((plain["env"], plain["pair"]), ({}, "commits"))

    def test_the_agents_a_mac_keeps_paused_are_in_the_record_of_a_side_that_ran(self):
        out, run, read = self.side({}, LARGE_SESSION_PAUSED_LABELS="com.example.reclaim com.example.vitals")
        record = read("head-1", "report.json")["run_here"]
        self.assertEqual(record["paused"], {"labels": ["com.example.reclaim", "com.example.vitals"], "unloaded_at_start": True, "loaded_during": []})
        self.assertNotIn("not_run=", out)
        self.assertEqual(self.side({})[2]("head-1", "side.json")["paused"]["labels"], [])  # a Mac that pauses nothing

    def test_a_paused_agent_that_is_loaded_again_ends_the_run_before_the_side_starts(self):
        out, run, read = self.side({"loaded": ["com.example.vitals"]}, LARGE_SESSION_PAUSED_LABELS="com.example.reclaim com.example.vitals")
        self.assertIn("NOT RUN: head run 1 (try 1)", out)
        self.assertIn("launchd has them loaded again: com.example.vitals.", out)
        self.assertIn("not_run=head run 1 (try 1)", out)
        self.assertFalse(os.path.exists(os.path.join(run, "starts")))    # the suite was never started
        self.assertFalse(os.path.exists(os.path.join(run, "head-1")))
        self.assertIn("com.example.vitals", text_of(run, "not-run.txt"))

    def test_one_that_is_loaded_while_a_side_is_timed_stops_it_and_the_next_try_is_not_run(self):
        out, run, read = self.side({}, seconds=6, LARGE_SESSION_PAUSED_LABELS="com.example.reclaim", LOADS="com.example.reclaim")
        self.assertIn("VOID: head run 1, try 1", out)
        self.assertIn("an agent this Mac keeps paused while it measures was loaded again (com.example.reclaim)", out)
        self.assertIn("NOT RUN: head run 1 (try 2)", out)
        stopped = read("void", "head-1.try1", "side.json")
        self.assertEqual([r["label"] for r in stopped["paused"]["loaded_during"]], ["com.example.reclaim"])
        self.assertIn("was loaded again while it was timed: com.example.reclaim", stopped["contaminated_why"])
        self.assertFalse(os.path.exists(os.path.join(run, "head-1", "report.json")))

    def test_a_stopped_suites_leftover_is_ended_by_its_pid(self):
        out, run, read = self.side({"1": ["build 500 80.0% xcodebuild"]}, seconds=30)
        self.assertIn("ending a process the stopped suite left", out)  # the stub's `sleep 30`, orphaned by the stop


class Watched(unittest.TestCase):
    """The accounts and process trees a Mac is told to watch: the CPU time they use beside a side."""

    #        pid, parent, uid, time, executable
    FIRST = [(10, 1, 5101, "0:01.00", "/usr/libexec/agent"), (11, 1, 5102, "1:00.50", "/Applications/Some.app/Contents/MacOS/Some"),
             (20, 1, 501, "0:10.00", "/opt/runner/bin/Runner.Worker"), (21, 20, 501, "0:02.00", "/bin/bash"), (22, 21, 501, "01:00:00.00", "(xcodebuild)"),
             (30, 1, 501, "9:00.00", "/usr/bin/other"), (31, 1, 0, "5:00.00", "/usr/libexec/airportd")]
    SECOND = [(10, 1, 5101, "0:01.50", "/usr/libexec/agent"),                                  # +0.5 s
              (12, 1, 5103, "0:00.25", "/usr/bin/new"),                                         # new: all of it
              (20, 1, 501, "0:10.00", "/opt/runner/bin/Runner.Worker"), (21, 20, 501, "0:03.00", "/bin/bash"),  # +1 s; 22 ended; 11 ended
              (23, 21, 5101, "0:00.10", "/usr/bin/git"),                                        # new, of an account and in the tree
              (30, 1, 501, "9:30.00", "/usr/bin/other"), (31, 1, 0, "5:30.00", "/usr/libexec/airportd")]

    def steps(self, *tables, **env):
        with tempfile.TemporaryDirectory() as tmp:
            fake = os.path.join(tmp, "bin")
            os.makedirs(fake)
            for n, table in enumerate(tables, 1):
                with open(os.path.join(tmp, f"table-{n}"), "w") as handle:
                    handle.write("".join(f"{pid:>5} {parent:>5} {uid:>5} {used:>12} {exe}\n" for pid, parent, uid, used, exe in table))
            with open(os.path.join(fake, "ps"), "w") as handle:
                handle.write(f'#!/bin/bash\nn=$(( $(cat "{tmp}/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "{tmp}/n"; cat "{tmp}/table-$n"\n')
            os.chmod(os.path.join(fake, "ps"), 0o755)
            body = "".join('watched_step "$T/state"\n' for _ in tables)
            done = shell(body, dict({"T": tmp, "PATH": fake + os.pathsep + os.environ["PATH"], "LARGE_SESSION_WATCH_UIDS": "5101 5102 5103 5104",
                                     "LARGE_SESSION_WATCH_TREES": "Runner.Worker"}, **env))
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.split("\n")[:-1]

    def test_the_first_look_sets_the_start_and_the_next_gives_what_was_used_since(self):
        # accounts: 10 +50, 12 +25, 23 +10 = 85; trees: 21 +100, 23 +10 = 110 (hundredths of a second)
        self.assertEqual(self.steps(self.FIRST, self.SECOND), ["0 0", "85 110"])

    def test_nothing_watched_costs_no_look(self):
        self.assertEqual(self.steps(self.FIRST, self.SECOND, LARGE_SESSION_WATCH_UIDS="", LARGE_SESSION_WATCH_TREES=""), ["0 0", "0 0"])

    def test_accounts_alone_or_trees_alone(self):
        self.assertEqual(self.steps(self.FIRST, self.SECOND, LARGE_SESSION_WATCH_TREES=""), ["0 0", "85 0"])
        self.assertEqual(self.steps(self.FIRST, self.SECOND, LARGE_SESSION_WATCH_UIDS=""), ["0 0", "0 110"])

    def test_over_is_more_than_the_limit_a_minute_for_either(self):
        over = lambda a, t, s, **env: shell(f"if watched_over {a} {t} {s}; then echo over; else echo under; fi", env).stdout.strip()  # noqa: E731
        self.assertEqual(over(500, 0, 60), "under")      # 5.0 CPU-seconds a minute: at the limit
        self.assertEqual(over(501, 0, 60), "over")
        self.assertEqual(over(0, 2000, 120), "over")     # the trees alone: 10 a minute
        self.assertEqual(over(2000, 0, 480), "under")    # 2.5 a minute over a whole side
        self.assertEqual(over(2000, 0, 480, LARGE_SESSION_WATCH_CPU_PER_MIN="2"), "over")
        self.assertEqual(shell("per_minute 2000 480", {}).stdout.strip(), "2.5")

    def test_this_macs_settings_are_read_and_the_callers_win(self):
        with tempfile.TemporaryDirectory() as root:
            with open(os.path.join(root, "host.env"), "w") as handle:
                handle.write("# the seats of the other sessions\nLARGE_SESSION_WATCH_UIDS=5101 5102\nLARGE_SESSION_WATCH_CPU_PER_MIN=7\nPATH=/nowhere\nnot a setting\n")
            show = 'echo "$WATCH_UIDS|$WATCH_CPU_PER_MIN|$WATCH_TREES"; command -v bash > /dev/null && echo path-kept'
            env = dict(os.environ, LARGE_SESSION_LIB="1", SCRIPT=SCRIPT, LARGE_SESSION_ROOT=root)
            for name in ("LARGE_SESSION_WATCH_UIDS", "LARGE_SESSION_WATCH_CPU_PER_MIN", "LARGE_SESSION_WATCH_TREES"):
                env.pop(name, None)
            run = lambda extra: subprocess.run(["bash", "-c", 'source "$SCRIPT"\n' + show], env=dict(env, **extra), capture_output=True, text=True)  # noqa: E731
            self.assertEqual(run({}).stdout.split(), ["5101", "5102|7|Runner.Worker", "path-kept"])
            self.assertEqual(run({"LARGE_SESSION_WATCH_CPU_PER_MIN": "3", "LARGE_SESSION_WATCH_UIDS": ""}).stdout.split(), ["|3|Runner.Worker", "path-kept"])

    def test_a_mac_whose_watched_accounts_are_at_work_is_not_quiet(self):
        body = ('look_for_load() { :; }\n'
                'watched_step() { local n=$(( $(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/n"; if (( n == 1 )); then echo "0 0"; else echo "$USED"; fi; }\n'
                'if seen="$(quiet_pair "$T/rows")"; then echo quiet; else echo "busy: $seen"; fi\n')
        with tempfile.TemporaryDirectory() as tmp:
            busy = shell(body, {"T": tmp, "USED": "40 0", "LARGE_SESSION_LOOK_SECONDS": "1", "LARGE_SESSION_WATCH_UIDS": "5101"}).stdout.strip()
        with tempfile.TemporaryDirectory() as tmp:
            calm = shell(body, {"T": tmp, "USED": "3 0", "LARGE_SESSION_LOOK_SECONDS": "1", "LARGE_SESSION_WATCH_UIDS": "5101"}).stdout.strip()
        self.assertTrue(busy.startswith("busy: watched - "), busy)  # 0.4 CPU-seconds in about a second: far over 5 a minute
        self.assertIn("the limit is 5", busy)
        self.assertEqual(calm, "quiet")


class Census(unittest.TestCase):
    """What every launchd job of the Mac used beside a side: a `ps` and a `launchctl` of our own first on PATH."""

    def census(self, tables, words, session, system, busy):
        me = os.getuid()
        with tempfile.TemporaryDirectory() as tmp:
            fake, out = os.path.join(tmp, "bin"), os.path.join(tmp, "out")
            os.makedirs(fake)
            os.makedirs(out)
            for n, table in enumerate(tables, 1):
                with open(os.path.join(tmp, f"table-{n}"), "w") as handle:
                    handle.write("".join(f"{pid:>5} {parent:>5} {me if uid is None else uid:>5} {used:>12} {exe}\n" for pid, parent, uid, used, exe in table))
            with open(os.path.join(tmp, "words"), "w") as handle:
                handle.write("".join(f"{pid:>5} {line}\n" for pid, line in words))
            with open(os.path.join(tmp, "session"), "w") as handle:
                handle.write("PID\tStatus\tLabel\n" + "".join(f"{pid}\t0\t{label}\n" for pid, label in session) + "-\t0\tcom.example.asleep\n")
            with open(os.path.join(tmp, "system"), "w") as handle:
                handle.write("system = {\n\tservices = {\n" + "".join(f"\t\t{pid:>8}      - \t{label}\n" for pid, label in system) + "\t}\n}\n")
            with open(os.path.join(out, "load-during.txt"), "w") as handle:
                handle.write("".join(f"{look} {pid} 55.0% name\n" for look, pid in busy))
            # ps: the table of the sample (the last one stays), or every process's words; launchctl: the two lists.
            with open(os.path.join(fake, "ps"), "w") as handle:
                handle.write(f'#!/bin/bash\ncase "$*" in *command=*) cat "{tmp}/words"; exit 0 ;; esac\n'
                             f'n=$(( $(cat "{tmp}/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "{tmp}/n"\n'
                             f'[[ -f "{tmp}/table-$n" ]] || n={len(tables)}\ncat "{tmp}/table-$n"\n')
            with open(os.path.join(fake, "launchctl"), "w") as handle:
                handle.write(f'#!/bin/bash\nif [[ "$1" == list ]]; then cat "{tmp}/session"; else cat "{tmp}/system"; fi\n')
            for name in ("ps", "launchctl"):
                os.chmod(os.path.join(fake, name), 0o755)
            body = ('census_start "$OUT" 0 "/Apps/cmux DEV t1.app" t1\n' 'until [[ "$(cat "$T/n" 2>/dev/null || echo 0)" -ge 3 ]]; do sleep 0.2; done\n'
                    'census_stop "$OUT"\ncat "$OUT/census.json"\n')
            done = shell(body, {"T": tmp, "OUT": out, "PATH": fake + os.pathsep + os.environ["PATH"], "LARGE_SESSION_CENSUS_SECONDS": 1})
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(done.stdout)

    #        pid, parent, uid (None: this account), time, executable
    FIRST = [(100, 1, None, "0:05.00", "/usr/bin/python3"), (101, 100, None, "0:01.00", "/usr/bin/du"), (200, 1, 0, "1:00.00", "/usr/libexec/airportd"),
             (300, 1, None, "0:00.50", "/Apps/cmux DEV t1.app/Contents/MacOS/cmux"), (400, 1, None, "0:02.00", "/opt/bin/cmux-holder"),
             (401, 400, 0, "0:03.00", "/usr/bin/top"), (500, 1, 5101, "0:10.00", "/usr/libexec/agent")]
    SECOND = [(100, 1, None, "0:06.00", "/usr/bin/python3"), (101, 100, None, "0:01.50", "/usr/bin/du"),   # +1.0 and +0.5: one run of the timer
              (110, 1, None, "0:00.80", "/usr/bin/python3"),                                               # its next run, new: all of it
              (200, 1, 0, "1:02.00", "/usr/libexec/airportd"),                                             # +2.0, a job of the system
              (300, 1, None, "0:01.50", "/Apps/cmux DEV t1.app/Contents/MacOS/cmux"), (400, 1, None, "0:02.00", "/opt/bin/cmux-holder"),
              (401, 400, 0, "0:04.00", "/usr/bin/top"),                                                    # the app +1.0, its terminal +1.0
              (500, 1, 5101, "0:10.10", "/usr/libexec/agent")]                                             # +0.1: under the floor

    def test_cpu_time_is_summed_per_job_and_per_run_and_the_benchmarks_own_is_set_apart(self):
        got = self.census([self.FIRST, self.SECOND], words=[(300, "/Apps/cmux DEV t1.app/Contents/MacOS/cmux"), (400, "/opt/bin/cmux-holder --owner abc:t1@def")],
                          session=[(100, "com.example.timer"), (110, "com.example.timer")], system=[(200, "com.apple.airportd")], busy=[(2, 101), (3, 101), (3, 200)])
        self.assertEqual(got["jobs"]["com.example.timer"], {"account": str(os.getuid()), "runs": 2, "cpu_s": 2.3, "cpu_s_per_run": 1.15,
                                                            "most_cpu_s_in_a_run": 1.5, "busy_looks": 2})
        self.assertEqual(got["jobs"]["system/com.apple.airportd"], {"account": "0", "runs": 1, "cpu_s": 2.0, "cpu_s_per_run": 2.0,
                                                                    "most_cpu_s_in_a_run": 2.0, "busy_looks": 1})
        self.assertEqual(list(got["jobs"]), ["com.example.timer", "system/com.apple.airportd"])  # the costliest first; the benchmark's own is no job
        self.assertEqual((got["benchmark_cpu_s"], got["small_ones_cpu_s"], got["others_cpu_s"]), (2.0, 0.1, 4.4))
        self.assertGreaterEqual(got["samples"], 3)
        self.assertEqual(got["every_s"], 1.0)

    def test_a_process_no_job_owns_is_named_by_what_it_is_and_whose(self):
        tables = [[(500, 1, 5101, "0:10.00", "/usr/libexec/agent")], [(500, 1, 5101, "0:11.00", "/usr/libexec/agent")]]
        got = self.census(tables, words=[], session=[], system=[], busy=[])
        self.assertEqual(got["jobs"], {"(agent) of account 5101": {"account": "5101", "runs": 1, "cpu_s": 1.0, "cpu_s_per_run": 1.0,
                                                                  "most_cpu_s_in_a_run": 1.0, "busy_looks": 0}})

    def test_no_census_unless_the_mac_asks_for_one(self):
        done = shell('census_start /nonexistent 0 "" ""; echo "pid=[$census_pid]"; census_stop /nonexistent; echo end', {})
        self.assertEqual(done.stdout.split(), ["pid=[]", "end"])


class Bundles(unittest.TestCase):
    """A commit that is on no branch of the repository comes as a git bundle and is named by its full id."""

    def test_a_bundled_commit_resolves_and_one_nobody_brought_does_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            work, origin, root = os.path.join(tmp, "work"), os.path.join(tmp, "origin.git"), os.path.join(tmp, "root")
            git = lambda where, *args: subprocess.run(["git", "-C", where, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", *args],  # noqa: E731
                                                      check=True, capture_output=True, text=True).stdout.strip()
            os.makedirs(work)
            git(work, "init", "-q", "-b", "main")
            git(work, "commit", "-q", "--allow-empty", "--no-verify", "-m", "one")
            one = git(work, "rev-parse", "HEAD")
            subprocess.run(["git", "clone", "-q", "--bare", work, origin], check=True, capture_output=True)
            os.makedirs(os.path.join(root, "bundles"))
            subprocess.run(["git", "clone", "-q", origin, os.path.join(root, "src")], check=True, capture_output=True)
            git(work, "checkout", "-q", "-b", "lane")
            git(work, "commit", "-q", "--allow-empty", "--no-verify", "-m", "two")
            two = git(work, "rev-parse", "HEAD")
            git(work, "bundle", "create", "-q", os.path.join(root, "bundles", "lane.bundle"), "main..lane")
            with open(os.path.join(root, "bundles", "broken.bundle"), "w") as handle:
                handle.write("no bundle\n")
            body = (f'resolve {two} || echo "rc=$?"\nresolve main || echo "rc=$?"\nresolve {"0" * 39}1 || echo "missing=$?"\n'
                    'git -C "$LARGE_SESSION_ROOT/src" rev-parse refs/bundles/lane/heads/lane\nls -a "$LARGE_SESSION_ROOT/bundles" | grep read\n')
            done = shell(body, {"LARGE_SESSION_ROOT": root})
            self.assertEqual(done.stdout.split("\n")[:-1], [two, one, "missing=1", two, ".read-lane"], done.stderr)
            self.assertIn("broken.bundle could not be read", done.stderr)

    def test_the_clone_starts_no_maintenance_of_its_own_after_a_fetch(self):
        """A fetch ends by starting git's maintenance, detached; it repacked the clone beside the side that followed."""
        with tempfile.TemporaryDirectory() as tmp:
            work, root = os.path.join(tmp, "work"), os.path.join(tmp, "root")
            os.makedirs(work)
            for args in (["init", "-q", "-b", "main"], ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                                                         "commit", "-q", "--allow-empty", "--no-verify", "-m", "one"]):
                subprocess.run(["git", "-C", work, *args], check=True, capture_output=True)
            os.makedirs(os.path.join(root, "bundles"))
            subprocess.run(["git", "clone", "-q", work, os.path.join(root, "src")], check=True, capture_output=True)
            read = 'git -C "$LARGE_SESSION_ROOT/src" config --get maintenance.auto || true; git -C "$LARGE_SESSION_ROOT/src" config --get gc.auto || true\n'
            done = shell("echo before; " + read + "resolve main >/dev/null; echo after; " + read, {"LARGE_SESSION_ROOT": root})
            self.assertEqual(done.stdout.split(), ["before", "after", "false", "0"], done.stderr)


class Pair(unittest.TestCase):
    """A switch pair: one app, two sides that differ only in the environment the app is started with."""

    def run_lines(self, body, **env):
        done = shell(body, env)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.splitlines()

    def test_a_pair_is_a_switch_pair_only_when_the_sides_are_one_app_of_one_commit(self):
        body = ('pair_of abc abc "/a/cmux DEV t.app" "/a/cmux DEV t.app" 2\n'   # one bundle, switches: a switch pair
                'pair_of abc abc "/a/cmux DEV t.app" "/a/cmux DEV t.app" 0\n'   # the same commit twice, no switch
                'pair_of abc def "/a/cmux DEV t.app" "/a/cmux DEV t.app" 2\n'   # two commits
                'pair_of abc abc "/a/cmux DEV t.app" "/b/cmux DEV u.app" 2\n')  # two apps of one commit
        self.assertEqual(self.run_lines(body), ["switch", "commits", "commits", "commits"])

    def test_a_switch_is_a_name_and_a_value(self):
        body = 'for pair in "A=1" "A_B2=" "A=x=y" "=1" "1A=1" "A" "A B=1" ""; do if env_pair "$pair"; then echo "yes"; else echo "no"; fi; done'
        self.assertEqual(self.run_lines(body), ["yes", "yes", "yes", "no", "no", "no", "no", "no"])

    def test_a_side_is_named_by_its_switches_in_the_order_of_their_names(self):
        self.assertEqual(self.run_lines('env_words "B=1" "A=0"; env_words; env_words "ONLY=1"'), ["A=0 B=1", "(none)", "ONLY=1"])

    def test_a_name_one_side_leaves_out_is_said(self):
        self.assertEqual(self.run_lines('env_one_sided "A=0" "B=0" -- "A=1" "C=1"; env_one_sided "A=0" -- "A=1"; echo end'), ["B C", "", "end"])

    def test_the_callers_shell_refuses_what_is_no_switch_before_it_asks_anything_of_the_mac(self):
        for flag in ("--head-env", "--base-env"):
            done = subprocess.run(["bash", SCRIPT, "abc", "abc", flag, "NOVALUE"], capture_output=True, text=True, timeout=30)
            self.assertEqual(done.returncode, 2, done.stderr)
            self.assertIn(f"{flag} NOVALUE: wanted NAME=VALUE", done.stderr)

    def test_the_job_takes_the_switches_of_each_side(self):
        text = text_of(SCRIPT)
        for flag in ("--base-env", "--head-env"):
            self.assertIn(f"      {flag})", text, flag)
        self.assertIn('--app-env "$one"', text)  # how a side's switches reach the suite

    def test_a_simulator_is_new_when_its_pid_was_not_there_at_the_look_before(self):
        body = ("sims_new $'100\\n200' $'100\\n200\\n300'\n" "sims_new '' $'7\\n8'\n" "sims_new $'100\\n200' $'200'\n" "sims_new '' ''\n" "echo end")
        self.assertEqual(self.run_lines(body), ["300", "7 8", "", "", "end"])

    def test_the_simulators_that_are_up_are_read_from_the_process_table(self):
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, "ps"), "w") as handle:
                handle.write("#!/bin/bash\ncat <<'TABLE'\n"
                             "  12933 /Library/Developer/CoreSimulator/Volumes/iOS_24A434/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.0.simruntime/Contents/Resources/RuntimeRoot/sbin/launchd_sim\n"
                             "  15410 launchd_sim\n    900 (launchd_sim)\n   8000 /usr/bin/launchd_simulator_helper\n     77 /sbin/launchd\n"
                             "TABLE\n")
            os.chmod(os.path.join(tmp, "ps"), 0o755)
            self.assertEqual(self.run_lines("sims_now", PATH=tmp + os.pathsep + os.environ["PATH"]), ["12933", "15410", "900"])

    def test_a_watched_file_is_changed_when_its_time_moved_or_it_appeared(self):
        with tempfile.TemporaryDirectory() as tmp:
            log, stamp = os.path.join(tmp, "warm.log"), os.path.join(tmp, "warm.stamp")
            with open(log, "w") as handle:
                handle.write("x\n")
            os.utime(log, (1_000_000, 1_000_000))
            body = ('a="$(files_stamp)"; echo "$a" | wc -l | tr -d " "\n'
                    'files_changed "$a" "$(files_stamp)"; echo "same"\n'
                    'touch "$LOG"; b="$(files_stamp)"; files_changed "$a" "$b"\n'
                    'touch "$STAMP"; files_changed "$b" "$(files_stamp)"\n')
            lines = self.run_lines(body, LOG=log, STAMP=stamp, LARGE_SESSION_WATCH_FILES=f"{log} {stamp}")
            self.assertEqual(lines, ["2", "", "same", log, stamp])
        self.assertEqual(self.run_lines('files_stamp; echo end', LARGE_SESSION_WATCH_FILES=""), ["end"])  # nothing watched: nothing asked


class Line(unittest.TestCase):
    """The line of waiting callers: tickets by arrival, the dead removed, the held passed."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="ls-line-")
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", self.tmp], check=False))
        self.env = dict(os.environ, LARGE_SESSION_LIB="1", SCRIPT=SCRIPT, LARGE_SESSION_ROOT=self.tmp)
        self.waiters = []

    def tearDown(self):
        for waiter in self.waiters:
            if waiter.poll() is None:
                os.kill(waiter.pid, signal.SIGCONT)
                waiter.kill()
                waiter.wait()
            waiter.stdout.close()

    def waiter(self, who: str) -> tuple:
        """A caller that took its ticket and waits: (process, ticket)."""
        process = subprocess.Popen(["bash", "-c", f'source "$SCRIPT"; take_ticket "{who}" BASE HEAD --arms small; echo "$ticket"; exec sleep 120'],
                                   env=self.env, stdout=subprocess.PIPE, text=True)
        self.waiters.append(process)
        return process, process.stdout.readline().strip()

    def ask(self, body: str) -> list:
        done = subprocess.run(["bash", "-c", 'source "$SCRIPT"\n' + body], env=self.env, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.split("\n")[:-1]

    def test_the_line_is_in_order_of_arrival_and_the_first_has_nobody_ahead(self):
        (_, one), (_, two), (_, three) = self.waiter("a"), self.waiter("b"), self.waiter("c")
        self.assertEqual(self.ask("queue_line"), [one, two, three])
        self.assertEqual(self.ask(f"queue_ahead {one}"), [])
        self.assertEqual(self.ask(f"queue_ahead {three}"), [one, two])
        self.assertEqual(self.ask("queue_ahead"), [one, two, three])  # a caller with no ticket passes nobody
        status = "\n".join(self.ask("queue_status"))
        self.assertIn("waiting 1: pid", status)
        self.assertIn("a: BASE HEAD --arms small", status)

    def test_a_waiter_that_is_gone_loses_its_place(self):
        (first, one), (_, two) = self.waiter("a"), self.waiter("b")
        first.kill()
        first.wait()
        self.assertEqual(self.ask(f"queue_ahead {two}"), [])
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "queue", one)))

    def test_a_ticket_whose_pid_is_another_process_now_is_removed(self):
        os.makedirs(os.path.join(self.tmp, "queue"))
        stale = os.path.join(self.tmp, "queue", f"{'0' * 20}-{os.getpid()}")
        with open(stale, "w") as handle:
            handle.write("Thu Jan 1 00:00:00 1970\nold\nBASE HEAD\n")
        self.assertEqual(self.ask("queue_line"), [])
        self.assertFalse(os.path.exists(stale))

    def test_a_waiter_held_stopped_keeps_its_place_and_lets_later_ones_pass(self):
        (first, one), (_, two) = self.waiter("a"), self.waiter("b")
        os.kill(first.pid, signal.SIGSTOP)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and self.ask(f"queue_ahead {two}"):
            time.sleep(0.2)
        self.assertEqual(self.ask(f"queue_ahead {two}"), [])
        self.assertEqual(self.ask("queue_line"), [one, two])
        self.assertIn("held stopped", "\n".join(self.ask("queue_status")))
        os.kill(first.pid, signal.SIGCONT)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and not self.ask(f"queue_ahead {two}"):
            time.sleep(0.2)
        self.assertEqual(self.ask(f"queue_ahead {two}"), [one])


class Slot(unittest.TestCase):
    """--slot: one command that is no run, in the line of the runs, under both locks."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="ls-slot-")
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", self.tmp], check=False))
        fake = os.path.join(self.tmp, "bin")
        os.makedirs(fake)
        with open(os.path.join(fake, "launchctl"), "w") as handle:
            handle.write("#!/bin/bash\nexit 1\n")  # no job of the runner's is running on this Mac, whatever runs there
        os.chmod(os.path.join(fake, "launchctl"), 0o755)
        self.root = os.path.join(self.tmp, "root")
        self.measure = os.path.join(self.tmp, "measure.lock")
        self.env = dict(os.environ, PATH=fake + os.pathsep + os.environ["PATH"], LARGE_SESSION_ROOT=self.root,
                        LARGE_SESSION_MEASURE_LOCK=self.measure, LARGE_SESSION_QUEUE_POLL="1", T=self.tmp)
        self.env.pop("LARGE_SESSION_LIB", None)

    def slot(self, *arguments, stdin: str = "", wait: bool = True):
        child = subprocess.Popen(["bash", SCRIPT, "--slot", *arguments], env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True)
        if not wait:
            child.stdin.write(stdin)
            child.stdin.close()
            return child
        out, _ = child.communicate(stdin, timeout=60)
        return child.returncode, out

    def test_the_command_runs_under_both_locks_with_the_callers_input_and_gives_them_back(self):
        script = ('cat "$LARGE_SESSION_MEASURE_LOCK/owner" > "$T/measure-owner"; cat "$LARGE_SESSION_ROOT/lock/owner" > "$T/owner"\n'
                  'bash "$SCRIPT_PATH" --status > "$T/status" 2>&1; echo "it ran"; exit 7\n')
        self.env["SCRIPT_PATH"] = SCRIPT
        code, out = self.slot("--who", "film", "--", "bash", "-s", stdin=script)
        self.assertEqual(code, 7, out)
        self.assertIn("it ran", out)
        self.assertIn("film", text_of(self.tmp, "owner"))
        self.assertIn("slot", text_of(self.tmp, "measure-owner"))
        self.assertIn("RUNNING", text_of(self.tmp, "status"))
        self.assertFalse(os.path.exists(self.measure))
        self.assertFalse(os.path.exists(os.path.join(self.root, "lock")))
        [run] = os.listdir(os.path.join(self.root, "runs"))
        self.assertEqual(text_of(self.root, "runs", run, "exit").strip(), "7")

    def test_the_limit_ends_the_command_by_its_pid_and_frees_the_mac(self):
        code, out = self.slot("--who", "slow", "--limit", "2", "--", "sleep", "30")
        self.assertEqual(code, 124, out)
        self.assertIn("are over", out)
        self.assertFalse(os.path.exists(self.measure))
        self.assertFalse(os.path.exists(os.path.join(self.root, "lock")))

    def test_a_second_caller_is_told_busy_or_waits_its_turn(self):
        first = self.slot("--who", "first", "--limit", "20", "--", "bash", "-c", 'until [ -f "$T/go" ]; do sleep 0.2; done; echo first-done', wait=False)
        deadline = time.time() + 20
        while not os.path.exists(self.measure) and time.time() < deadline:
            time.sleep(0.1)
        code, out = self.slot("--who", "second", "--", "true")
        self.assertEqual(code, 75, out)
        self.assertIn("BUSY", out)
        self.assertIn("first", out)
        second = self.slot("--who", "second", "--wait", "--", "bash", "-c", 'cat "$LARGE_SESSION_ROOT/lock/owner"; echo second-done', wait=False)
        time.sleep(1.5)
        self.assertIsNone(second.poll())  # in line behind the first
        open(os.path.join(self.tmp, "go"), "w").close()
        self.assertIn("first-done", first.communicate(timeout=30)[0])
        out = second.communicate(timeout=30)[0]
        self.assertEqual(second.returncode, 0, out)
        self.assertIn("second-done", out)
        self.assertFalse(os.path.exists(self.measure))

    def test_without_a_command_it_is_a_usage_error(self):
        code, out = self.slot("--who", "nobody")
        self.assertEqual(code, 2, out)
        self.assertIn("usage", out)


class Script(unittest.TestCase):
    def test_help_is_the_header_and_the_version_is_stated(self):
        done = subprocess.run(["bash", SCRIPT, "--help"], capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("large-session-run-here.sh BASE HEAD", done.stdout)
        self.assertIn("first come, first served", done.stdout)
        self.assertNotIn("set -euo pipefail", done.stdout)
        version = shell('runner_version "$SCRIPT"; runner_version /dev/null; echo end', {})
        self.assertEqual(version.stdout.split(), [str(int(version.stdout.split()[0])), "end"])
        self.assertGreaterEqual(int(version.stdout.split()[0]), 2)

    def test_the_console_user_is_the_session_on_the_screen_not_the_last_login(self):
        import plistlib
        users = [{"kCGSSessionUserNameKey": "tests-02", "kCGSSessionOnConsoleKey": False}, {"kCGSSessionUserNameKey": "bench", "kCGSSessionOnConsoleKey": True}]
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, "users.plist"), "wb") as handle:
                plistlib.dump({"IOConsoleUsers": users}, handle)
            for name, body in (("ioreg", f'cat "{tmp}/users.plist"'), ("stat", "echo tests-02")):  # /dev/console is the last login's
                with open(os.path.join(tmp, name), "w") as handle:
                    handle.write(f"#!/bin/bash\n{body}\n")
                os.chmod(os.path.join(tmp, name), 0o755)
            path = tmp + os.pathsep + os.environ["PATH"]
            self.assertEqual(shell("console_user", {"PATH": path}).stdout.strip(), "bench")
            with open(os.path.join(tmp, "users.plist"), "wb") as handle:
                handle.write(b"not a property list")
            self.assertEqual(shell("console_user", {"PATH": path}).stdout.strip(), "tests-02")  # no list: the device's owner

    def test_a_mac_that_does_not_build_refuses_a_commit_whose_app_is_not_cached(self):
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, "root", "cache", "apps", "k1-bench", "cmux DEV t.app"))
            with open(os.path.join(tmp, "root", "cache", "apps", "k1-bench", "ok"), "w"):
                pass
            with open(os.path.join(tmp, "root", "no-build"), "w") as handle:
                handle.write("apps are built on the build Mac\n")
            body = ('RUN="$TMP/run"; mkdir -p "$RUN"; worktree() { echo "$TMP/tree"; }; link_build() { :; }\n'
                    'app_key() { echo "$KEY"; }\nif build abc123abc123abc123; then echo rc=0; else echo "rc=$?"; fi')
            env = {"TMP": tmp, "LARGE_SESSION_ROOT": os.path.join(tmp, "root")}
            cached = shell(body, dict(env, KEY="k1-bench"))
            self.assertIn("cmux DEV t.app\nrc=0", cached.stdout, cached.stderr)
            refused = shell(body, dict(env, KEY="k2-bench"))
            self.assertIn("rc=1", refused.stdout)
            self.assertIn("refused, this Mac does not build", refused.stderr)
            self.assertIn("cache/apps/k2-bench", refused.stderr)

    def test_the_job_keeps_the_arguments_a_waiting_caller_of_the_older_script_passes(self):
        # Callers that were already waiting when the script was replaced start `runner.sh --job RUN BASE HEAD --tag-who W ...`.
        text = text_of(SCRIPT)
        for flag in ("--runs", "--harness", "--build-only", "--loaded-ok", "--tag-who", "--tag", "--fixture", "--head-app", "--verify-pr",
                     "--base-from", "--target", "--base-app"):
            self.assertIn(f"      {flag})", text, flag)


if __name__ == "__main__":
    unittest.main()
