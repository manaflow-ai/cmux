#!/usr/bin/env bash
# Static check for the main-thread-blocking patterns banned by
# plans/cmux-next/architecture.md section 5a ("The main thread never waits").
#
# Scans Swift sources under Packages/macOS/CmuxNext/Sources. A hit is allowed
# only when the same line, or a comment line directly above it, carries a
# reviewed `// concurrency-allow: <reason>` comment with a non-empty reason.
#
# Rule sets:
#   everywhere: waits, sleeps, sync hops to main, raw locks, nested run-loop
#               spinning, synchronous XPC, blocking FileHandle reads, pipe writes
#               on the caller's thread (PipeFeed; a write end under another name
#               in the same file too), dlopen
#               (dyld's loader lock), whole-file code signature validation,
#               unbounded AsyncStream buffers, and deadlines raced inside a
#               task group (the group waits for a loser that ignores
#               cancellation, so the deadline becomes a hang).
#   macOS services: a direct question to one that may never answer (the login
#               item service, the permission checks), in any module. Ask through
#               CmuxNextWakeups' SystemServiceCall: off the main thread, with a
#               limit (cmux#89074). SYSTEM_SERVICE_PENDING counts the known ones
#               per file, shrink only.
#   main-actor modules (the uiSwiftSettings targets, main-actor by default):
#               blocking descriptor IO and synchronous file reads, because
#               unannotated code there runs on the main thread.
#   idle wakeups (plans/cmux-next/idle-wakeups.md; everywhere except the
#               CmuxNextWakeups module, which holds the sanctioned primitives
#               FrameScheduler, DemandTimer, Backoff): timers of any kind,
#               raw display links, sleeps, and loops that can spin
#               (`while true`, `while !Task.isCancelled`, `repeat {`). Nothing
#               may poll. A reviewed exception carries
#               `// wakeup-allow: <reason>` on the line or the comment block
#               directly above.
#   service code (Daemon, Cloud, Mobile, Control, and the App's *Service /
#               *Store / Cloud files): a fire-and-forget `Task {` statement.
#               Store the handle and cancel it with its owner, or say who
#               owns it with `// task-owner: <reason>` (plans/cmux-next/state-audit.md).
#   model checks (Tests/**/*ModelCheckTests.swift): every suite is declared
#               `nonisolated`. An exhaustive exploration is seconds to minutes
#               of CPU; in a main-actor test target it runs on the main actor
#               and stalls every main-actor test in the `swift test` process
#               past its time limit (feat-cmux-next CI, 2026-10-02).
#   Synchronization: `import Synchronization` needs macOS 15; CmuxNext runs
#               on macOS 14 and uses CmuxNextCompat's Mutex/Atomic.
#               CHECK_CONCURRENCY_ONLY=synchronization runs only this rule
#               (safe-push blocks on it).
#   isolated deinit: never (cx-t7hu), nor a plain deinit in main-actor
#               scope of a uiSwiftSettings target, which is isolated by default
#               there. Its runtime hop
#               (swift_task_deinitOnExecutor) traps when the object is released
#               inline inside an action's task-local scope under CEF. Write
#               `nonisolated deinit`, with main-actor cleanup in
#               `guard Thread.isMainThread else { return }` plus
#               `MainActor.assumeIsolated { ... }`.
#   generic main-actor class: a class in main-actor code that is generic by
#               its own parameters or by context (nested in a generic type, in
#               an extension of one in any file, in a generic function or under
#               a `where` clause) declares `nonisolated deinit`. Without one its
#               deinit is isolated, and the Release compile's optimizer crashes
#               on it (EarlyPerfInliner, swift-frontend 6.3, macOS 14 target:
#               #23050's FirstMouseHostingView, fixed in #23233; #20408's
#               ThemedPicker.Coordinator; 6bf522e6cdd's ObservedMap.Slot).
#               scripts/cmux-next/swift_scope.py is the one detector; the
#               pre-push guardrails.py applies the same one to what a push adds.
#               A class generic only through an extension names the
#               declaration that makes it so (`generic context: <file>:<line>`):
#               crash-class-gate.sh --pr counts a PR that changes that file.
#   workspace opens: `NSWorkspace.shared.open(url)` and the Finder reveal
#               calls block the main thread in LaunchServices (cx-050n); only
#               CmuxNextCompat/NSWorkspace+Background.swift makes them.
#   workspace app opens: an NSWorkspace open or launch that takes a
#               configuration, `open(_:withApplicationAt:configuration:)`,
#               `open(_:configuration:)` and `openApplication(at:configuration:)`,
#               on any receiver and across lines. Only NSWorkspace+Background.swift
#               makes them: its helpers (`openInBackground(_:withApplicationAt:)`,
#               `openAwaitingResult`, `openApplicationInBackground(at:)`) refuse in
#               a test process, so no `swift test` run opens another app (cmux#73000;
#               tests/test_check_concurrency_app_opens.py).
#   pipe reads: `availableData` inside a `readabilityHandler` closure. A
#               failed read(2) (EBADF, EIO) raises an Objective-C exception
#               Swift cannot catch, which aborts the app (cmuxterm-hq#4753);
#               use CmuxNextCompat's `handle.readReady()`. A reviewed
#               exception carries `// pipe-read-allow: <reason>`.
#   caller-isolated blocking (scripts/cmux-next/caller_isolation.py): a blocking
#               call (the everywhere rules, raw FileHandle reads and writes,
#               Process run and wait, CmuxNextCompat's `blocking*` seams) in an
#               async function that is not `@concurrent` and not an actor's or
#               another global actor's. Under NonisolatedNonsendingByDefault it
#               runs on its caller's actor: awaited from the main actor, on the
#               main thread (ProcessRunner's 391 s stdin write, 2026-11-09). Mark
#               it `@concurrent` or move the call into `work.run(_, mayBlock:)`;
#               a reviewed exception carries `// caller-isolation-allow: <reason>`.
#               caller-isolated-blocking-pending.json lists the files that had
#               hits when the rule landed, with their counts (shrink only: more
#               hits fail, fewer print a note to lower the count).
#   CHECK_CONCURRENCY_ONLY=crash-class runs only the isolated-deinit,
#               generic-class deinit, task-local, workspace-open, workspace
#               app-open and pipe-read rules; CI blocks on it.
#   task-local bindings: only `$local.withValueInTask` (CmuxNextActions/
#               TaskLocal+InTask.swift) calls `.withValue(`. Bound where no task
#               is current, a task local lives in the thread's fallback storage,
#               and an isolated deinit run inline there makes the Swift 6.2
#               runtime free() a marker its global task allocator made (cx-bpcj).
#
#   closure-holding locks (#40144): no `withLock` on a Mutex or
#               OSAllocatedUnfairLock whose value is a closure, an optional
#               one or a tuple holding one (each call wraps the stored closure
#               in two more thunks; the watchdog's onStall grew 74,661 frames
#               deep and overflowed the main thread's stack). Use `load()` /
#               `store(_:)` or keep the closure in a struct
#               (scripts/cmux-next/check-closure-mutex.py; also in crash-class).
#
# Usage: scripts/cmux-next/check-concurrency.sh [package-root]
set -euo pipefail
root="${1:-$(git rev-parse --show-toplevel)/Packages/macOS/CmuxNext}"
scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -I -B - "$root" "$scripts_dir/check-main-actor-work.py" "$scripts_dir/swift_scope.py" \
    "$scripts_dir/caller_isolation.py" "$scripts_dir/caller-isolated-blocking-pending.json" <<'PY'
import importlib.util
import json
import atexit
import multiprocessing
import signal
import subprocess
import os
import re
import sys
import threading

root = sys.argv[1]
# Lexical isolation scopes (nonisolated, @concurrent, actor, Task.detached,
# @MainActor) come from check-main-actor-work.py, so both checks agree on
# which lines are main-actor code.
_spec = importlib.util.spec_from_file_location("main_actor_scope", sys.argv[2])
main_actor_scope = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(main_actor_scope)
# The generic-class deinit detector guardrails.py shares (one crash class, one detector).
_spec = importlib.util.spec_from_file_location("cmux_next_swift_scope", sys.argv[3])
swift_scope = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = swift_scope
_spec.loader.exec_module(swift_scope)
# The caller-isolated blocking rule (see the header) and its shrink-only pending counts.
_spec = importlib.util.spec_from_file_location("cmux_next_caller_isolation", sys.argv[4])
caller_isolation = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(caller_isolation)
# CHECK_CONCURRENCY_CALLER_PENDING names another list (tests/test_check_concurrency_caller_isolated.py).
CALLER_PENDING_PATH = os.environ.get("CHECK_CONCURRENCY_CALLER_PENDING") or sys.argv[5]
CALLER_PENDING = {}
if os.path.exists(CALLER_PENDING_PATH):
    with open(CALLER_PENDING_PATH, encoding="utf-8") as handle:
        CALLER_PENDING = json.load(handle)["files"]
sources = os.path.join(root, "Sources")

# Targets built with `.defaultIsolation(MainActor.self)`: every target whose
# swiftSettings are `uiSwiftSettings` in Package.swift. Read from the manifest
# (swift_scope.package_targets, each target call alone, its `path:` honored),
# so a new UI target is scanned without an edit here (a hand list missed 21).
def package_targets(package_root):
    with open(os.path.join(package_root, "Package.swift"), encoding="utf-8") as handle:
        targets = swift_scope.package_targets(handle.read())
    if not any(target.main for target in targets):
        sys.exit("check-concurrency: no uiSwiftSettings targets found in Package.swift")
    return targets

TARGETS = package_targets(root)

EVERYWHERE = [
    ("DispatchQueue.main.sync", r"DispatchQueue\.main\.sync\b"),
    # `.wait(owner:` is CmuxNextWakeups' Backoff: an awaited clock sleep, the very primitive the
    # sleep rule's hint names, never a blocking wait (FreeTierAttestProvider needed an allow for it).
    ("blocking wait (semaphore/group/condition)", r"\.wait\((?!owner:)(timeout:|wallTimeout:|until:)?[^)]*\)"),
    ("DispatchSemaphore", r"\bDispatchSemaphore\("),
    ("DispatchGroup (wait-capable)", r"\bDispatchGroup\(\)"),
    ("Thread.sleep", r"\bThread\.sleep\b"),
    ("C sleep", r"(?<!await )(?<![.\w])(usleep|nanosleep|sleep)\("),
    ("Process.waitUntilExit", r"\bwaitUntilExit\("),
    ("NSLock (use Mutex; never hold a lock across IO or await)", r"\bNS(Recursive)?Lock\(|\bNSConditionLock\("),
    ("os_unfair_lock", r"\bos_unfair_lock"),
    ("pthread mutex/cond", r"\bpthread_(mutex|cond)_(lock|wait|timedwait)\("),
    ("asyncAfter (use an injected Clock)", r"\basyncAfter\("),
    ("nested run loop", r"\bCFRunLoopRunInMode\(|\bRunLoop\.(current|main)\.run\(|\.run\(mode:[^)]*before:"),
    ("synchronous XPC", r"synchronousRemoteObjectProxy"),
    ("blocking FileHandle read", r"readDataToEndOfFile\(|readData\(ofLength:|\.availableData\b|\breadToEnd\(\)"),
    # A pipe write can wait however few the bytes: a child that never reads, or a fresh pipe when
    # the kernel's pipe memory is used up. ProcessRunner wrote two tokens to a child's stdin on the
    # main actor and the NIGHTLY main thread waited in write(2) for 391 s (2026-11-09). Feed stdin
    # with CmuxNextCompat's PipeFeed (its own queue; writes and close in order).
    ("pipe write on the caller's thread (use PipeFeed)", r"\bfileHandleForWriting\.write\("),
    ("infinite poll", r"\bpoll\([^)]*,\s*-1\s*\)"),
    # Both resolve every local name through DNS/mDNS and have blocked the
    # main thread for ~35 s. Use gethostname or SCDynamicStoreCopyComputerName.
    ("blocking host-name lookup (Host.current / ProcessInfo.hostName)", r"\bHost\.current\(\)|\bprocessInfo\.hostName\b"),
    # dlopen holds dyld's loader lock while it maps, validates and fixes up the image; every
    # main-thread dlopen, dladdr and image lookup waits for that lock, on any thread's load.
    # The CEF framework's off-main load held it ~2 s on a cold cache and hung the main thread
    # (Sentry MainThreadHang in dyld4::APIs::dlopen_from). Read the file into the cache first,
    # and say why the load is short.
    ("dlopen (holds dyld's loader lock: main-thread dlopen/dladdr wait on it from any thread)", r"(?:^|[^.\w]|Darwin\.)dlopen\s*\("),
    # Static code validation hashes the whole file (72 MB acpmux, the 367 MiB CEF framework):
    # seconds on a cold file cache. Never on the main thread; cache the verdict by file identity.
    ("SecStaticCodeCheckValidity (hashes the whole file; never on the main thread)",
     r"\bSecStaticCodeCheckValidity(WithErrors)?\s*\("),
    # architecture.md 5a: no unbounded buffers. `makeStream()` without a
    # policy and the `AsyncStream { }` initializer default to unbounded.
    ("unbounded AsyncStream buffer (give it a cap and an overflow policy)",
     r"bufferingPolicy:\s*\.unbounded\b|\bmakeStream\((of:\s*[\w.<>\[\]: ]+\.self\s*)?\)"
     r"|\bAsync(Throwing)?Stream(<[^>]*>)?(\([^)]*\.self\))?\s*\{\s*(\[[^\]]*\]\s*)?\w+\s+in\b"),
]

# Every call that suspends for a duration: Task.sleep, a clock's or sleeper's
# `.sleep(for:/until:)`, and an awaited injected sleeper (`try await sleep(delay)`,
# `await self.sleep(d)`: the `Sleep` closure CLAUDE.md prescribes for tests).
# One definition for the idle-wakeup rule and the task-group deadline rule;
# scripts/cmux-next/guardrails.py has no sleep rule of its own.
SLEEP_CALL = (r"\bTask\.sleep\(|\.sleep\((for|until):|\bclock\.sleep\b"
              r"|\bawait\s+(?:[A-Za-z_]\w*\??\.)*sleep\(")

# Idle wakeups: nothing polls; waits are events, one-shot DemandTimer
# deadlines, Backoff after a failure, or FrameClient frames.
WAKEUP_PRIMITIVES_MODULE = "CmuxNextWakeups"
WAKEUP_RULES = [
    ("timer (use DemandTimer for a one-shot deadline, FrameClient for animation frames)",
     r"\bTimer\.(scheduledTimer|publish)\b|\bTimer\((timeInterval|fire|fireAt)|\bNSTimer\b|\bCFRunLoopTimerCreate|\bmakeTimerSource\(|\brepeating:\s*\.(seconds|milliseconds|microseconds|nanoseconds|never)"),
    ("raw display link (use a FrameClient of the window's FrameScheduler)",
     r"\bdisplayLink\(target:|\bCADisplayLink\(|\bCVDisplayLink"),
    ("sleep (wait for an event; DemandTimer for a deadline, Backoff.wait after a failure)", SLEEP_CALL),
    ("loop that can spin (block or await readiness; end on EOF and fatal errors)",
     r"\bwhile\s+true\b|\bwhile\s+!\s*(Task\.)?isCancelled\b|\brepeat\s*\{"),
]
WAKEUP_ALLOW = re.compile(r"//\s*wakeup-allow:\s*\S")
# Files another agent is rewriting right now, so they cannot take an inline
# comment without a conflict. Temporary: remove the entry when that work lands.
WAKEUP_PENDING_FILES: set[str] = set()
# KNOWN main-thread signature checks, moved off main by #22814 (a high-risk-tier PR
# that waits for a person: acpmux trust and the updater). Only the rule for
# SecStaticCodeCheckValidity is waived here; #22814 removes these entries.
SIGNATURE_PENDING_FILES: set[str] = {
    "CmuxNextAgentPane/AcpmuxServerPeer.swift",
    "CmuxNextUpdater/UpdateDropBack.swift",
}
SIGNATURE_RULE = "SecStaticCodeCheckValidity (hashes the whole file; never on the main thread)"

# A macOS service answers these synchronously, and not at all while it is stuck: asked on the main thread at
# launch, that left cmux open with an empty first window for good (cmux#89074). Making the SMAppService is the
# hit, so a call under another name counts too.
SYSTEM_SERVICE = re.compile(r"\bSMAppService\.(mainApp\b|(agent|daemon|loginItem)\()"
                            r"|\bCG(Preflight|Request)(ScreenCapture|PostEvent|ListenEvent)Access\("
                            r"|\bAXIsProcessTrusted(WithOptions)?\(")
# Prefix of this rule's counts beside the caller-isolated ones in a chunk's result.
SERVICE_COUNT = "service:"
SYSTEM_SERVICE_ASKED = re.compile(r"\.ask\s*[({]")
SYSTEM_SERVICE_NEEDLES = ("SMAppService.", "AXIsProcessTrusted", "CGPreflight", "CGRequest")
SYSTEM_SERVICE_RULE = ("direct question to a macOS service that may never answer; ask through SystemServiceCall "
                       "(off the main thread, with a limit)")
# The ones there when the rule landed, by file: lower a count when one goes, never raise it.
SYSTEM_SERVICE_PENDING = {
    "CmuxNextAgentPane/AgentPaneDictationHandoff.swift": 2,
    "CmuxNextApp/Control/DebugAXFrame.swift": 2,
    "CmuxNextApp/Server/ServerHelperClient.swift": 1,
    "CmuxNextApp/Server/ServerStopServing.swift": 4,
    "CmuxNextBrowser/Core/BrowserSystemCaptureGate.swift": 2,
    "CmuxNextDesign/Windows/WindowFrame+ScreenCaptureKit.swift": 1,
    "CmuxNextMacScreen/MacDisplayCapture.swift": 1,
    "CmuxNextMacScreen/MacScreenAppPaneFollow.swift": 1,
    "CmuxNextMacScreen/MacScreenShareHost.swift": 3,
    "CmuxNextMacScreen/MacScreenStreamChild.swift": 1,
    "CmuxNextOnboarding/Immersive/HandoffWindowMover.swift": 1,
    "CmuxNextOnboarding/Immersive/LaunchAtLoginItem.swift": 3,
    "CmuxNextOnboarding/Steps/SystemSettingsList.swift": 1,
    "CmuxNextRemoteView/Upstream/RemoteUpstreamPermissions.swift": 1,
    "CmuxNextServer/ServerLaunchAgent.swift": 2,
}
# CHECK_CONCURRENCY_SERVICE_PENDING ("FILE=N,...") names other counts (tests/test_check_concurrency_system_services.py).
if "CHECK_CONCURRENCY_SERVICE_PENDING" in os.environ:
    SYSTEM_SERVICE_PENDING = {
        name: int(count) for name, _, count in
        (entry.partition("=") for entry in os.environ["CHECK_CONCURRENCY_SERVICE_PENDING"].split(",") if entry)
    }

# A task group whose body sleeps within this many lines is a deadline race.
TASK_GROUP_WINDOW = 8
TASK_GROUP = re.compile(r"\bwith(Throwing)?(Discarding)?TaskGroup\b")
GROUP_SLEEP = re.compile(SLEEP_CALL)

# macOS 14 floor (plans/cmux-next/macos-floor.md): Synchronization (Mutex,
# Atomic) needs macOS 15; CmuxNextCompat has the same API on macOS 14.
SYNCHRONIZATION_IMPORT = re.compile(r"^\s*(@\w+\s+)*((public|internal|package|private|fileprivate)\s+)?import\s+Synchronization\b")
SYNCHRONIZATION_RULE = "import Synchronization: use CmuxNextCompat (macOS 14 floor)"
# Files under a WINDOW FREEZE held by another lane that still import it.
# Temporary: the owner switches them to CmuxNextCompat, then drops the entry.
SYNCHRONIZATION_PENDING_FILES: set[str] = set()
# `--only synchronization` (safe-push's blocking check) runs only this rule.
ONLY = os.environ.get("CHECK_CONCURRENCY_ONLY", "")

# CmuxNextCompat implements the sanctioned Mutex (the Synchronization.Mutex API
# on macOS 14, plans/cmux-next/macos-floor.md) over os_unfair_lock; everyone
# else uses that Mutex instead of a raw lock.
LOCK_PRIMITIVES_MODULES = {"CmuxNextCompat"}

SERVICE_MODULES = {"CmuxNextDaemon", "CmuxNextCloud", "CmuxNextMobile", "CmuxNextControl"}
SERVICE_APP_FILE = re.compile(r"^CmuxNextApp/(Cloud/.*|.*(Service|Store)(\+\w+)?\.swift)$")
# A `Task {` that starts a statement: its handle is discarded.
UNOWNED_TASK = re.compile(r"^\s*(if [^{]*\{\s*)?Task(\.detached)?(\s*\(priority:[^)]*\))?\s*\{")
TASK_OWNER = re.compile(r"//\s*(task-owner|concurrency-allow):\s*\S")

MAIN_ACTOR = [
    ("blocking descriptor IO on the main actor",
     r"(^|[^.\w]|Darwin\.)(read|write|recv|send|connect|accept|select)\(\s*(fd|descriptor|socket|masterFD|self\.fd|client)\w*\s*,"),
    ("poll on the main actor", r"(^|[^.\w])poll\(&"),
    ("synchronous file read on the main actor", r"\b(Data|String)\(contentsOf(File)?:"),
    ("synchronous GPU readback on the main actor (CoreImage/Metal wait)", r"\bcreateCGImage\(|\bwaitUntilCompleted\(|\bwaitUntilScheduled\("),
    # A line for the app's output log waits for the file or pipe behind it: NotificationCenterService.note's held the
    # main thread 205 ms in write(2) under the stressed sidebar-scroll benchmark, and behind a pipe nobody reads it
    # never returns. CmuxNextCompat's OutputLines writes them on a queue of its own, in order.
    ("standard error or output write on the main actor (use OutputLines)", r"\bFileHandle\.standard(Error|Output)\.write\("),
]

ISOLATED_DEINIT = re.compile(r"^\s*isolated\s+deinit\b")
# A plain deinit takes the target's default isolation: main-actor in a uiSwiftSettings target.
PLAIN_DEINIT = re.compile(r"^\s*deinit\b")
TASK_LOCAL_BINDING = re.compile(r"\.withValue\s*\(")
TASK_LOCAL_HELPER = "CmuxNextActions/TaskLocal+InTask.swift"
# NSWorkspace.shared.open(x) with one argument, and the Finder reveal calls.
WORKSPACE_SYNC = re.compile(r"NSWorkspace\.shared\.(open\((?:[^,()]|\([^()]*\))*\)|activateFileViewerSelecting\(|selectFile\(|openFile\(|launchApplication\()")
WORKSPACE_HELPER = "CmuxNextCompat/NSWorkspace+Background.swift"
# NSWorkspace's opens and launches that take a configuration (`open(_:withApplicationAt:configuration:)`,
# `open(_:configuration:)`, `openApplication(at:configuration:)`), on any receiver: `.shared`, an injected `workspace`,
# `self` in an extension. An app's own opener protocols (`open(_:withApplicationAt:)`, no configuration) are not
# NSWorkspace's and do not match; nor do the helpers, whose names differ, nor a `func open(` declaration.
WORKSPACE_APP_OPEN_CALL = re.compile(r"(?<!func )(?<![\w])(open|openApplication)\s*\(")
WORKSPACE_APP_OPEN_RULE = ("NSWorkspace app open or launch outside NSWorkspace+Background.swift (its helpers refuse in a "
                           "test process, cmux#73000); use openInBackground(_:withApplicationAt:), openAwaitingResult "
                           "or openApplicationInBackground(at:)")
# How many lines one call's arguments may span.
WORKSPACE_APP_OPEN_WINDOW = 8


def workspace_app_open(code, lines, index):
    """Whether `code` (line `index`) starts an NSWorkspace open or launch with a configuration: an `open(` whose
    arguments have a top-level `configuration:`, or an `openApplication(at:` that has one. The arguments are read to
    their closing parenthesis, across up to WORKSPACE_APP_OPEN_WINDOW lines."""
    for match in WORKSPACE_APP_OPEN_CALL.finditer(code):
        text = code[match.end():]
        following = index + 1
        while True:
            depth, top, closed = 1, [], False
            for ch in text:
                if ch in "([{":
                    depth += 1
                elif ch in ")]}":
                    depth -= 1
                    if depth == 0:
                        closed = True
                        break
                if depth == 1:
                    top.append(ch)
            if closed or following >= len(lines) or following > index + WORKSPACE_APP_OPEN_WINDOW:
                break
            text += "\n" + lines[following].split("//", 1)[0]
            following += 1
        arguments = "".join(top)
        if not re.search(r"(?:^|[,\s])configuration\s*:", arguments):
            continue
        if match.group(1) == "openApplication" and not re.match(r"\s*at\s*:", arguments):
            continue
        return True
    return False
ALLOW = re.compile(r"//\s*concurrency-allow:\s*\S")
# The pipe-write rule above, through another name: a write end bound to a name in the same file
# (`let writer = pipe.fileHandleForWriting`, `$0.input = input.fileHandleForWriting`, then
# `self.input = writer`) and written there (`writer.write(contentsOf:)`, `Darwin.write(writer.fileDescriptor, ...)`,
# or a descriptor bound from it: `let fd = stdin.fileHandleForWriting.fileDescriptor; write(fd, ...)`).
# PhoneProcess, ChildProcess and MobileHostProcess wrote stdin this way on the main actor after #39998
# caught only the direct spelling (cmuxterm-hq#8608).
PIPE_WRITE_RULE = "pipe write on the caller's thread (use PipeFeed)"
PIPE_WRITE_HANDLE = re.compile(r"(?:\$0\.|\b)(\w+)\s*(?::\s*FileHandle\??\s*)?=\s*[\w.$\[\]?]*\bfileHandleForWriting\b(\.fileDescriptor\b)?(?!\s*\.(?!fileDescriptor\b))")
PIPE_WRITE_REBIND = re.compile(r"(?:\$0\.|\b)(\w+)\s*=\s*(?:self\.|state\.|\$0\.)?(\w+)\s*(?:$|[,;)}])")


def pipe_write_names(lines):
    """The names a file binds to a pipe's write end, and to that end's descriptor, followed through plain rebinds."""
    handles, descriptors = set(), set()
    for line in lines:
        if "fileHandleForWriting" not in line or COMMENT_ONLY.match(line):
            continue
        for match in PIPE_WRITE_HANDLE.finditer(line):
            (descriptors if match.group(2) else handles).add(match.group(1))
    if not handles and not descriptors:
        return handles, descriptors
    changed = True
    while changed:
        changed = False
        for line in lines:
            if COMMENT_ONLY.match(line):
                continue
            for match in PIPE_WRITE_REBIND.finditer(line):
                name, source = match.group(1), match.group(2)
                for names in (handles, descriptors):
                    if source in names and name not in names and name != source:
                        names.add(name)
                        changed = True
    handles.discard("fileHandleForWriting")
    return handles, descriptors


def pipe_write_alias_rule(lines):
    handles, descriptors = pipe_write_names(lines)
    patterns = []
    if handles:
        names = "|".join(sorted(map(re.escape, handles)))
        patterns.append(rf"(?<![.\w])(?:self\.|state\.|\$0\.)?(?:{names})\??\.write\(")
        patterns.append(rf"(?:^|[^.\w]|Darwin\.)write\(\s*(?:self\.|state\.|\$0\.)?(?:{names})\??\.fileDescriptor\b")
    if descriptors:
        names = "|".join(sorted(map(re.escape, descriptors)))
        patterns.append(rf"(?:^|[^.\w]|Darwin\.)write\(\s*(?:self\.|state\.|\$0\.)?(?:{names})\s*,")
    return re.compile("|".join(patterns)) if patterns else None
COMMENT_ONLY = re.compile(r"^\s*(//|\*|/\*)")
# A readability handler's closure literal, and `availableData` read inside one (cmuxterm-hq#4753).
READABILITY_HANDLER = re.compile(r"\breadabilityHandler\s*=\s*\{")
# `readabilityHandler =` at the end of a line: the closure's `{` opens the next code line.
READABILITY_HANDLER_PENDING = re.compile(r"\breadabilityHandler\s*=\s*$")
AVAILABLE_DATA = re.compile(r"\bavailableData\b")
PIPE_READ_ALLOW = re.compile(r"//\s*pipe-read-allow:\s*\S")


def swift_code_mask(text):
    """`text` with comment and string-literal characters turned to spaces (newlines kept), so only
    code is left: `//` and nested `/* */` comments, "..." and multiline literals, raw `#"..."#`
    literals, and an interpolation `\\(...)` inside a literal stays code."""
    out = list(text)
    n = len(text)
    i = 0
    # The open contexts, innermost last: ("block", depth), ("string", quotes, hashes) or
    # ("interp", paren depth) for an interpolation, which is code inside a string.
    stack = []

    def blank(a, b):
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        top = stack[-1] if stack else None
        if top is None or top[0] == "interp":
            if text.startswith("//", i):
                j = text.find("\n", i)
                j = n if j < 0 else j
                blank(i, j)
                i = j
            elif text.startswith("/*", i):
                stack.append(["block", 1])
                blank(i, i + 2)
                i += 2
            elif text[i] == '"' or (text[i] == "#" and re.match(r'#+"', text[i:])):
                hashes = len(re.match(r"#*", text[i:]).group(0))
                quotes = 3 if text.startswith('"""', i + hashes) else 1
                stack.append(["string", quotes, hashes])
                blank(i, i + hashes + quotes)
                i += hashes + quotes
            else:
                if top is not None:
                    if text[i] == "(":
                        top[1] += 1
                    elif text[i] == ")":
                        top[1] -= 1
                        if top[1] == 0:
                            stack.pop()
                            blank(i, i + 1)
                i += 1
        elif top[0] == "block":
            if text.startswith("/*", i):
                top[1] += 1
                blank(i, i + 2)
                i += 2
            elif text.startswith("*/", i):
                top[1] -= 1
                blank(i, i + 2)
                i += 2
                if top[1] == 0:
                    stack.pop()
            else:
                blank(i, i + 1)
                i += 1
        else:
            _, quotes, hashes = top
            escape = "\\" + "#" * hashes
            close = '"' * quotes + "#" * hashes
            if text.startswith(escape + "(", i):
                stack.append(["interp", 1])
                blank(i, i + len(escape) + 1)
                i += len(escape) + 1
            elif text.startswith(escape, i):
                blank(i, i + len(escape) + 1)
                i += len(escape) + 1
            elif text.startswith(close, i):
                stack.pop()
                blank(i, i + len(close))
                i += len(close)
            elif quotes == 1 and text[i] == "\n":
                stack.pop()  # an unterminated literal ends at the line
                i += 1
            else:
                blank(i, i + 1)
                i += 1
    return "".join(out)


def readability_handler_code(lines):
    """For each line inside a `readabilityHandler = { ... }` closure (the line that opens one counts),
    its code with comments and string literals blanked (swift_code_mask), so a match is code, not
    text; None for a line outside one. The closure's extent is found by brace depth over that code."""
    inside = [None] * len(lines)
    text = "\n".join(lines)
    if "readabilityHandler" not in text:
        return inside  # most files: skip the character scan
    masked = swift_code_mask(text).split("\n")
    depth = 0
    open_handlers = []  # the depth of each enclosing handler's opening brace
    pending = False  # the previous code line ended `readabilityHandler =`
    for index, code in enumerate(masked):
        opening = {match.end() - 1 for match in READABILITY_HANDLER.finditer(code)}
        stripped = code.lstrip()
        if pending and stripped:
            if stripped.startswith("{"):
                opening.add(len(code) - len(stripped))
            pending = False
        if READABILITY_HANDLER_PENDING.search(code):
            pending = True
        was_inside = bool(open_handlers)
        for column, char in enumerate(code):
            if char == "{":
                depth += 1
                if column in opening:
                    open_handlers.append(depth)
                    was_inside = True
            elif char == "}":
                if open_handlers and open_handlers[-1] == depth:
                    open_handlers.pop()
                depth -= 1
        if was_inside:
            inside[index] = code
    return inside

def crash_class_hits(code, lines, index, default_main, main_lines, relative, generic_declared, handler_code):
    """The crash-class rules (CHECK_CONCURRENCY_ONLY=crash-class; CI blocks on them)."""
    hits = []
    if ISOLATED_DEINIT.match(code):
        hits.append("isolated deinit (its hop traps inside an action's task-local scope, cx-t7hu; "
                    "write nonisolated deinit with MainActor.assumeIsolated on the main thread)")
    if PLAIN_DEINIT.match(code) and default_main and main_lines[index]:
        hits.append("deinit of a main-actor class in a main-actor-default target is isolated (its hop traps "
                    "inside an action's task-local scope, cx-t7hu); write nonisolated deinit")
    judged = (swift_scope.judge(lines, index, generic_declared.__contains__, main_lines, default_main)
              if "class" in code else None)
    if judged is not None and not swift_scope.escaped(lines, index, swift_scope.GENERIC_CLASS_ALLOW):
        # A class generic only by an extension of a type declared generic in another file names that
        # declaration: a change there makes it a candidate, so crash-class-gate.sh --pr counts that file too.
        context = "; ".join(f"generic context: {site}" for name in judged.extended for site in generic_declared[name])
        hits.append("generic main-actor class with no `nonisolated deinit` (generic by itself or by context; its "
                    "isolated deinit crashes the Release compile's optimizer, #23050 / #23233); declare "
                    "`nonisolated deinit {}`" + (f" ({context})" if context else ""))
    if TASK_LOCAL_BINDING.search(code) and relative != TASK_LOCAL_HELPER and not allowed(lines, index):
        hits.append("task local bound with withValue (where no task is current the runtime frees a marker "
                    "with free() that its task allocator made, cx-bpcj); use $local.withValueInTask")
    if WORKSPACE_SYNC.search(code) and relative != WORKSPACE_HELPER and not allowed(lines, index):
        hits.append("synchronous NSWorkspace open or reveal (LaunchServices and Finder calls block the main "
                    "thread until the watchdog fires, cx-050n); use openInBackground / revealInBackground")
    if relative != WORKSPACE_HELPER and workspace_app_open(code, lines, index) and not allowed(lines, index):
        hits.append(WORKSPACE_APP_OPEN_RULE)
    if handler_code[index] is not None and AVAILABLE_DATA.search(handler_code[index]) \
            and not allowed(lines, index, PIPE_READ_ALLOW):
        hits.append("availableData in a readabilityHandler (a failed read raises an Objective-C exception Swift "
                    "cannot catch, which aborts the app, cmuxterm-hq#4753); switch on handle.readReady(): "
                    ".bytes, .retry (return), .end (clear the handler)")
    return hits


def allowed(lines, index, escape=ALLOW):
    if escape.search(lines[index]):
        return True
    j = index - 1
    # A contiguous comment block directly above the hit may carry the escape.
    while j >= 0 and COMMENT_ONLY.match(lines[j]):
        if escape.search(lines[j]):
            return True
        j -= 1
    return False

_EVERYWHERE_NEEDLES = {
    "DispatchQueue.main.sync": ("DispatchQueue.main.sync",),
    "blocking wait (semaphore/group/condition)": (".wait(",),
    "DispatchSemaphore": ("DispatchSemaphore(",),
    "DispatchGroup (wait-capable)": ("DispatchGroup()",),
    "Thread.sleep": ("Thread.sleep",),
    "C sleep": ("sleep(",),
    "Process.waitUntilExit": ("waitUntilExit(",),
    "NSLock (use Mutex; never hold a lock across IO or await)": ("Lock(",),
    "os_unfair_lock": ("os_unfair_lock",),
    "pthread mutex/cond": ("pthread_",),
    "asyncAfter (use an injected Clock)": ("asyncAfter(",),
    "nested run loop": ("CFRunLoopRunInMode(", "RunLoop.", ".run(mode:"),
    "synchronous XPC": ("synchronousRemoteObjectProxy",),
    "blocking FileHandle read": ("readDataToEndOfFile(", "readData(ofLength:", ".availableData", "readToEnd()"),
    "pipe write on the caller's thread (use PipeFeed)": ("fileHandleForWriting.write(",),
    "infinite poll": ("poll(",),
    "blocking host-name lookup (Host.current / ProcessInfo.hostName)": ("Host.current()", "processInfo.hostName"),
    "dlopen (holds dyld's loader lock: main-thread dlopen/dladdr wait on it from any thread)": ("dlopen",),
    "SecStaticCodeCheckValidity (hashes the whole file; never on the main thread)": ("SecStaticCodeCheckValidity",),
    "unbounded AsyncStream buffer (give it a cap and an overflow policy)": (
        "bufferingPolicy:", "makeStream(", "AsyncStream", "AsyncThrowingStream",
    ),
}
_MAIN_NEEDLES = {
    "blocking descriptor IO on the main actor": (
        ("read(", "write(", "recv(", "send(", "connect(", "accept(", "select("),
        ("fd", "descriptor", "socket", "masterFD", "client"),
    ),
    "poll on the main actor": (("poll(&",), ()),
    "synchronous file read on the main actor": (("(contentsOf",), ()),
    "synchronous GPU readback on the main actor (CoreImage/Metal wait)": (
        ("createCGImage(", "waitUntilCompleted(", "waitUntilScheduled("), ()
    ),
    "standard error or output write on the main actor (use OutputLines)": (("FileHandle.standard",), ()),
}
_WAKEUP_NEEDLES = {
    "timer (use DemandTimer for a one-shot deadline, FrameClient for animation frames)": (
        "Timer.", "Timer(", "NSTimer", "CFRunLoopTimerCreate", "makeTimerSource(", "repeating:",
    ),
    "raw display link (use a FrameClient of the window's FrameScheduler)": (
        "displayLink(target:", "CADisplayLink(", "CVDisplayLink",
    ),
    "sleep (wait for an event; DemandTimer for a deadline, Backoff.wait after a failure)": ("sleep",),
    "loop that can spin (block or await readiness; end on EOF and fatal errors)": ("while", "repeat"),
}
rules_all = [(name, re.compile(rx), _EVERYWHERE_NEEDLES.get(name, ())) for name, rx in EVERYWHERE]
rules_wakeup = [(name, re.compile(rx), _WAKEUP_NEEDLES.get(name, ())) for name, rx in WAKEUP_RULES]
rules_main = [(name, re.compile(rx), _MAIN_NEEDLES.get(name, ((), ()))) for name, rx in MAIN_ACTOR]
SYNCHRONIZATION_IMPORT_M = re.compile(SYNCHRONIZATION_IMPORT.pattern, re.M)
ISOLATED_DEINIT_M = re.compile(ISOLATED_DEINIT.pattern, re.M)
PLAIN_DEINIT_M = re.compile(PLAIN_DEINIT.pattern, re.M)
UNOWNED_TASK_M = re.compile(UNOWNED_TASK.pattern, re.M)
CLASS_DECL_M = re.compile(r"(?:^|[\s)])(?:final\s+)?class\s+(?!(?:func|var|let|subscript|init|deinit|override)\b)[A-Za-z_]\w*", re.M)
# The everywhere rules that name a call that blocks the thread it runs on (not a lock, a timer or a buffer).
CALLER_NOT_BLOCKING = ("DispatchSemaphore", "DispatchGroup", "NSLock", "os_unfair_lock", "asyncAfter", "unbounded")
caller_blocking = [re.compile(rx) for name, rx in EVERYWHERE if not name.startswith(CALLER_NOT_BLOCKING)]
_CALLER_NEEDLES = (
    "DispatchQueue.main.sync", ".wait(", "Thread.sleep", "sleep(", "waitUntilExit(", "pthread_",
    "CFRunLoopRunInMode(", "RunLoop.", ".run(mode:", "synchronousRemoteObjectProxy",
    "readDataToEndOfFile(", "readData(ofLength:", ".availableData", "readToEnd()",
    "fileHandleForWriting.write(", "poll(", "Host.current()", "processInfo.hostName",
    "dlopen", "SecStaticCodeCheckValidity", ".write(contentsOf:", ".write(to",
    ".createDirectory(", ".removeItem(", ".moveItem(", ".copyItem(", ".replaceItemAt(",
    ".read(upToCount:", ".run()", "blocking",
)

failures = 0
walk_paths = []
for dirpath, _, files in os.walk(sources):
    for filename in sorted(files):
        if filename.endswith(".swift"):
            walk_paths.append(os.path.join(dirpath, filename))

_root_norm = os.path.normpath(root)
_root_prefix = _root_norm.rstrip(os.sep) + os.sep
_root_prefix_len = len(_root_prefix)
_sources_norm = os.path.normpath(sources)
_sources_prefix = _sources_norm.rstrip(os.sep) + os.sep
_sources_prefix_len = len(_sources_prefix)
_want_generic = ONLY != "synchronization"
_want_actors = not ONLY


def _read_swift_utf8(path):
    with open(path, "rb") as handle:
        raw = handle.read()
    text = raw.decode("utf-8")
    return text.replace("\r\n", "\n").replace("\r", "\n") if "\r" in text else text


def _conc_pass1_chunk(paths):
    generic_items = []
    actor_names_found = set()
    for path in paths:
        with open(path, "rb") as handle:
            raw = handle.read()
        need_gen = _want_generic and b"<" in raw
        need_act = _want_actors and b"actor" in raw
        if not need_gen and not need_act:
            continue
        text = raw.decode("utf-8")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        if need_gen:
            decls = swift_scope.generic_declarations(text)
            if decls:
                site = (path[_root_prefix_len:] if path.startswith(_root_prefix) else os.path.relpath(path, root)).replace(os.sep, "/")
                generic_items.append((site, decls))
        if need_act:
            masked_text = main_actor_scope.mask_code(text)
            actor_names_found.update(caller_isolation.actor_names((masked_text,)))
    return generic_items, actor_names_found


ASYNC_BINDING = re.compile(r"\bawait\b.*\.withValue\s*\(")
SUITE_DECL = re.compile(r"^\s*(@\w+(\([^)]*\))?\s+)*((public|internal|package|fileprivate|private|final)\s+)*(struct|final class|class|enum)\s+\w+ModelCheckTests\b")
shared_root = os.path.normpath(os.path.join(root, "..", "..", "Shared"))
tests = os.path.join(root, "Tests")


def _scan_shared_root_task(s_root):
    out = []
    if ONLY == "synchronization" or not os.path.isdir(s_root):
        return out
    s_parent = os.path.dirname(s_root)
    for dirpath, _, files in os.walk(s_root):
        if os.sep + "Sources" + os.sep not in dirpath + os.sep:
            continue
        for filename in sorted(files):
            if not filename.endswith(".swift"):
                continue
            path = os.path.join(dirpath, filename)
            with open(path, "rb") as handle:
                raw = handle.read()
            if b".withValue" not in raw:
                continue
            text = raw.decode("utf-8")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            lines = text.split("\n")
            for index, line in enumerate(lines):
                if (COMMENT_ONLY.match(line) or not TASK_LOCAL_BINDING.search(line) or ASYNC_BINDING.search(line)
                        or allowed(lines, index)):
                    continue
                out.append((
                    f"concurrency: {os.path.relpath(path, s_parent)}:{index + 1}: task local bound with "
                    "withValue in a shared package (where no task is current the runtime frees a marker with free() "
                    "that its task allocator made, cx-bpcj); bind it inside a task and say so with // concurrency-allow:",
                    f"    {line.strip()}",
                ))
    return out


def _scan_model_check_tests_task(t_root):
    out = []
    if ONLY or not os.path.isdir(t_root):
        return out
    for dirpath, _, files in os.walk(t_root):
        for filename in sorted(files):
            if not filename.endswith("ModelCheckTests.swift"):
                continue
            path = os.path.join(dirpath, filename)
            with open(path, encoding="utf-8") as handle:
                lines = handle.read().split("\n")
            for index, line in enumerate(lines):
                if SUITE_DECL.match(line) and not re.search(r"\bnonisolated\b", line):
                    out.append((
                        f"concurrency: {os.path.relpath(path, root)}:{index + 1}: model check suite on the main actor "
                        "(declare it `@Suite(.serialized) nonisolated struct`)",
                        f"    {line.strip()}",
                    ))
    return out


def _run_closure_mutex_task(script_dir, c_roots):
    _spec = importlib.util.spec_from_file_location(
        "check_closure_mutex", os.path.join(script_dir, "check-closure-mutex.py"))
    mod = importlib.util.module_from_spec(_spec)
    sys.modules[_spec.name] = mod
    _spec.loader.exec_module(mod)
    return list(mod.check(c_roots))


def _run_per_call_temp_files_task(script_dir, t_roots):
    _spec = importlib.util.spec_from_file_location(
        "check_per_call_temp_files", os.path.join(script_dir, "check-per-call-temp-files.py"))
    mod = importlib.util.module_from_spec(_spec)
    sys.modules[_spec.name] = mod
    _spec.loader.exec_module(mod)
    return list(mod.check(t_roots))


generic_declared = {}
actors = set()


def _conc_pass2_chunk_with_state(args):
    global generic_declared, actors
    paths, generic_declared, actors = args
    return _conc_pass2_chunk(paths)


def _conc_pass2_chunk(paths):
    out_lines = []
    chunk_failures = 0
    chunk_caller_counts = {}
    for path in paths:
        text = _read_swift_utf8(path)
        relative = path[_sources_prefix_len:] if path.startswith(_sources_prefix) else os.path.relpath(path, sources)
        rel_slash = relative.replace(os.sep, "/")
        rel_root = path[_root_prefix_len:] if path.startswith(_root_prefix) else os.path.relpath(path, root)
        rel_root_slash = rel_root.replace(os.sep, "/")
        module = relative.split(os.sep)[0]

        check_sync_import = (
            ONLY != "crash-class"
            and module not in LOCK_PRIMITIVES_MODULES
            and rel_slash not in SYNCHRONIZATION_PENDING_FILES
            and "Synchronization" in text
            and bool(SYNCHRONIZATION_IMPORT_M.search(text))
        )
        if ONLY == "synchronization":
            if not check_sync_import:
                continue
            for index, line in enumerate(text.split("\n")):
                if COMMENT_ONLY.match(line):
                    continue
                code = line.split("//", 1)[0] if "//" in line and '"' not in line else line
                if SYNCHRONIZATION_IMPORT.match(code):
                    out_lines.append(f"concurrency: {rel_root}:{index + 1}: {SYNCHRONIZATION_RULE}")
                    out_lines.append(f"    {line.strip()}")
                    chunk_failures += 1
            continue

        default_main = swift_scope.default_isolation(rel_root_slash, TARGETS) is True
        lines = None

        if (
            not ONLY
            and ("async" in text or "MainActor.run" in text or "Task" in text)
            and any(needle in text for needle in _CALLER_NEEDLES)
        ):
            masked = main_actor_scope.mask_code(text)
            lines = text.split("\n")
            found = caller_isolation.hits(lines, masked, default_main, caller_blocking, actors)
            if found:
                chunk_caller_counts[rel_slash] = len(found)
            if len(found) > CALLER_PENDING.get(rel_slash, 0):
                for index in found:
                    out_lines.append(f"concurrency: {rel_root}:{index + 1}: {caller_isolation.RULE}")
                    out_lines.append(f"    {lines[index].strip()}")
                    chunk_failures += 1
                if rel_slash in CALLER_PENDING:
                    out_lines.append(f"    ({rel_slash} is pending with {CALLER_PENDING[rel_slash]}; it now has {len(found)})")

        has_iso_deinit = "deinit" in text and "isolated" in text and bool(ISOLATED_DEINIT_M.search(text))
        has_plain_deinit = default_main and "deinit" in text and bool(PLAIN_DEINIT_M.search(text))
        has_class = "class" in text and bool(CLASS_DECL_M.search(text))
        has_task_local = rel_slash != TASK_LOCAL_HELPER and ".withValue" in text and bool(TASK_LOCAL_BINDING.search(text))
        has_ws_sync = rel_slash != WORKSPACE_HELPER and "NSWorkspace.shared." in text and bool(WORKSPACE_SYNC.search(text))
        has_ws_app_open = (
            rel_slash != WORKSPACE_HELPER
            and "configuration" in text
            and "open" in text
            and bool(WORKSPACE_APP_OPEN_CALL.search(text))
        )
        has_handler = "readabilityHandler" in text and "availableData" in text
        has_crash_class = (
            has_iso_deinit or has_plain_deinit or has_class or has_task_local
            or has_ws_sync or has_ws_app_open or has_handler
        )

        if ONLY == "crash-class":
            if not has_crash_class:
                continue
            if lines is None:
                lines = text.split("\n")
            main_lines = main_actor_scope.main_actor_lines(lines, default_main) if (has_plain_deinit or has_class) else None
            handler_code = readability_handler_code(lines) if has_handler else None
            for index, line in enumerate(lines):
                if COMMENT_ONLY.match(line):
                    continue
                code = line.split("//", 1)[0] if "//" in line and '"' not in line else line
                hits = []
                if has_iso_deinit and ISOLATED_DEINIT.match(code):
                    hits.append("isolated deinit (its hop traps inside an action's task-local scope, cx-t7hu; "
                                "write nonisolated deinit with MainActor.assumeIsolated on the main thread)")
                if has_plain_deinit and PLAIN_DEINIT.match(code) and main_lines[index]:
                    hits.append("deinit of a main-actor class in a main-actor-default target is isolated (its hop traps "
                                "inside an action's task-local scope, cx-t7hu); write nonisolated deinit")
                if has_class and "class" in code:
                    judged = swift_scope.judge(lines, index, generic_declared.__contains__, main_lines, default_main)
                    if judged is not None and not swift_scope.escaped(lines, index, swift_scope.GENERIC_CLASS_ALLOW):
                        context = "; ".join(f"generic context: {site}" for name in judged.extended for site in generic_declared[name])
                        hits.append("generic main-actor class with no `nonisolated deinit` (generic by itself or by context; its "
                                    "isolated deinit crashes the Release compile's optimizer, #23050 / #23233); declare "
                                    "`nonisolated deinit {}`" + (f" ({context})" if context else ""))
                if has_task_local and TASK_LOCAL_BINDING.search(code) and not allowed(lines, index):
                    hits.append("task local bound with withValue (where no task is current the runtime frees a marker "
                                "with free() that its task allocator made, cx-bpcj); use $local.withValueInTask")
                if has_ws_sync and WORKSPACE_SYNC.search(code) and not allowed(lines, index):
                    hits.append("synchronous NSWorkspace open or reveal (LaunchServices and Finder calls block the main "
                                "thread until the watchdog fires, cx-050n); use openInBackground / revealInBackground")
                if has_ws_app_open and workspace_app_open(code, lines, index) and not allowed(lines, index):
                    hits.append(WORKSPACE_APP_OPEN_RULE)
                if has_handler and handler_code[index] is not None and AVAILABLE_DATA.search(handler_code[index]) and not allowed(lines, index, PIPE_READ_ALLOW):
                    hits.append("availableData in a readabilityHandler (a failed read raises an Objective-C exception Swift "
                                "cannot catch, which aborts the app, cmuxterm-hq#4753); switch on handle.readReady(): "
                                ".bytes, .retry (return), .end (clear the handler)")
                for name in hits:
                    out_lines.append(f"concurrency: {rel_root}:{index + 1}: {name}")
                    out_lines.append(f"    {line.strip()}")
                    chunk_failures += 1
            continue

        is_service = module in SERVICE_MODULES or SERVICE_APP_FILE.match(rel_slash) is not None
        active_all = [
            (name, rx) for name, rx, needles in rules_all
            if not (module in LOCK_PRIMITIVES_MODULES and name == "os_unfair_lock")
            and not (name == SIGNATURE_RULE and rel_slash in SIGNATURE_PENDING_FILES)
            and (not needles or any(n in text for n in needles))
            and rx.search(text)
        ]
        active_main = [
            (name, rx) for name, rx, (n1, n2) in rules_main
            if (not n1 or any(n in text for n in n1))
            and (not n2 or any(n in text for n in n2))
            and rx.search(text)
        ]
        active_wakeup = (
            [
                (name, rx) for name, rx, needles in rules_wakeup
                if (not needles or any(n in text for n in needles)) and rx.search(text)
            ]
            if (module != WAKEUP_PRIMITIVES_MODULE and rel_slash not in WAKEUP_PENDING_FILES)
            else []
        )
        has_system_service = any(n in text for n in SYSTEM_SERVICE_NEEDLES) and bool(SYSTEM_SERVICE.search(text))
        service_lines = []
        has_pipe_alias = "fileHandleForWriting" in text
        has_task_group = "TaskGroup" in text and bool(TASK_GROUP.search(text))
        has_unowned_task = is_service and "Task" in text and bool(UNOWNED_TASK_M.search(text))

        if not (
            check_sync_import or has_crash_class or active_all or active_main
            or active_wakeup or has_pipe_alias or has_task_group or has_unowned_task or has_system_service
        ):
            continue

        if lines is None:
            lines = text.split("\n")
        need_main = has_plain_deinit or has_class or bool(active_main)
        main_lines = main_actor_scope.main_actor_lines(lines, default_main) if need_main else None
        handler_code = readability_handler_code(lines) if has_handler else None
        pipe_alias = pipe_write_alias_rule(lines) if has_pipe_alias else None

        for index, line in enumerate(lines):
            if COMMENT_ONLY.match(line):
                continue
            code = line.split("//", 1)[0] if "//" in line and '"' not in line else line
            if check_sync_import and SYNCHRONIZATION_IMPORT.match(code):
                out_lines.append(f"concurrency: {rel_root}:{index + 1}: {SYNCHRONIZATION_RULE}")
                out_lines.append(f"    {line.strip()}")
                chunk_failures += 1
            hits = []
            if has_crash_class:
                if has_iso_deinit and ISOLATED_DEINIT.match(code):
                    hits.append("isolated deinit (its hop traps inside an action's task-local scope, cx-t7hu; "
                                "write nonisolated deinit with MainActor.assumeIsolated on the main thread)")
                if has_plain_deinit and PLAIN_DEINIT.match(code) and main_lines[index]:
                    hits.append("deinit of a main-actor class in a main-actor-default target is isolated (its hop traps "
                                "inside an action's task-local scope, cx-t7hu); write nonisolated deinit")
                if has_class and "class" in code:
                    judged = swift_scope.judge(lines, index, generic_declared.__contains__, main_lines, default_main)
                    if judged is not None and not swift_scope.escaped(lines, index, swift_scope.GENERIC_CLASS_ALLOW):
                        context = "; ".join(f"generic context: {site}" for name in judged.extended for site in generic_declared[name])
                        hits.append("generic main-actor class with no `nonisolated deinit` (generic by itself or by context; its "
                                    "isolated deinit crashes the Release compile's optimizer, #23050 / #23233); declare "
                                    "`nonisolated deinit {}`" + (f" ({context})" if context else ""))
                if has_task_local and TASK_LOCAL_BINDING.search(code) and not allowed(lines, index):
                    hits.append("task local bound with withValue (where no task is current the runtime frees a marker "
                                "with free() that its task allocator made, cx-bpcj); use $local.withValueInTask")
                if has_ws_sync and WORKSPACE_SYNC.search(code) and not allowed(lines, index):
                    hits.append("synchronous NSWorkspace open or reveal (LaunchServices and Finder calls block the main "
                                "thread until the watchdog fires, cx-050n); use openInBackground / revealInBackground")
                if has_ws_app_open and workspace_app_open(code, lines, index) and not allowed(lines, index):
                    hits.append(WORKSPACE_APP_OPEN_RULE)
                if has_handler and handler_code[index] is not None and AVAILABLE_DATA.search(handler_code[index]) and not allowed(lines, index, PIPE_READ_ALLOW):
                    hits.append("availableData in a readabilityHandler (a failed read raises an Objective-C exception Swift "
                                "cannot catch, which aborts the app, cmuxterm-hq#4753); switch on handle.readReady(): "
                                ".bytes, .retry (return), .end (clear the handler)")
            if active_all or (active_main and main_lines[index]):
                line_allowed = None
                for name, rx in (active_all + active_main if (active_main and main_lines[index]) else active_all):
                    if rx.search(code):
                        if line_allowed is None:
                            line_allowed = allowed(lines, index)
                        if not line_allowed:
                            hits.append(name)
            if (has_system_service and SYSTEM_SERVICE.search(code) and not SYSTEM_SERVICE_ASKED.search(code)
                    and not allowed(lines, index)):
                service_lines.append(index)
            if pipe_alias is not None and PIPE_WRITE_RULE not in hits and pipe_alias.search(code) and not allowed(lines, index):
                hits.append(PIPE_WRITE_RULE)
            if has_task_group and TASK_GROUP.search(code) and not allowed(lines, index):
                window = lines[index + 1:index + 1 + TASK_GROUP_WINDOW]
                if any(GROUP_SLEEP.search(other) for other in window):
                    hits.append("deadline raced in a task group (it waits for a loser that ignores cancellation; "
                                "race with a continuation, as ControlDeadline does)")
            if active_wakeup:
                wakeup_hits = [name for name, rx in active_wakeup if rx.search(code)]
                if wakeup_hits and not allowed(lines, index, WAKEUP_ALLOW):
                    hits += wakeup_hits
            if has_unowned_task and UNOWNED_TASK.search(code) and not allowed(lines, index, TASK_OWNER):
                hits.append("unowned Task in service code (store and cancel the handle, or `// task-owner: <reason>`)")
            for name in hits:
                out_lines.append(f"concurrency: {rel_root}:{index + 1}: {name}")
                out_lines.append(f"    {line.strip()}")
                chunk_failures += 1
        known = SYSTEM_SERVICE_PENDING.get(rel_slash, 0)
        if service_lines:
            chunk_caller_counts[SERVICE_COUNT + rel_slash] = len(service_lines)
        if len(service_lines) > known:
            for index in service_lines:
                out_lines.append(f"concurrency: {rel_root}:{index + 1}: {SYSTEM_SERVICE_RULE}")
                out_lines.append(f"    {lines[index].strip()}")
                chunk_failures += 1
            if known:
                out_lines.append(f"    ({rel_slash} is pending with {known}; it now has {len(service_lines)})")
    return out_lines, chunk_failures, chunk_caller_counts


_workers = min(os.cpu_count() or 1, 8)
_can_fork = (
    len(walk_paths) >= 256
    and _workers >= 2
    and threading.active_count() == 1
    and hasattr(os, "fork")
    and getattr(sys.modules.get(__name__), "_conc_pass1_chunk", None) is _conc_pass1_chunk
    and getattr(sys.modules.get(__name__), "_conc_pass2_chunk", None) is _conc_pass2_chunk
)
_script_dir = os.path.dirname(sys.argv[2])
_closure_roots = [root] + ([shared_root] if os.path.isdir(shared_root) else [])

_SUB_CHECK_HELPER = (
    "import importlib.util, json, sys; "
    "spec = importlib.util.spec_from_file_location(sys.argv[1], sys.argv[2]); "
    "mod = importlib.util.module_from_spec(spec); sys.modules[spec.name] = mod; "
    "spec.loader.exec_module(mod); print(json.dumps(list(mod.check(sys.argv[3:]))))"
)
_sub_procs = []


def _spawn_sub_check(mod_name, script_name, roots):
    proc = subprocess.Popen(
        [sys.executable, "-I", "-B", "-c", _SUB_CHECK_HELPER, mod_name, os.path.join(_script_dir, script_name), *roots],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    _sub_procs.append(proc)
    return proc


def _collect_sub_check(proc, fallback_fn, *fallback_args):
    out, _ = proc.communicate()
    if proc.returncode == 0:
        return json.loads(out)
    return fallback_fn(*fallback_args)


def _cleanup_sub_procs():
    for proc in _sub_procs:
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                try:
                    proc.terminate()
                except OSError:
                    pass
    for proc in _sub_procs:
        if proc.poll() is None:
            try:
                proc.wait(timeout=3)
            except Exception:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    try:
                        proc.kill()
                    except OSError:
                        pass


atexit.register(_cleanup_sub_procs)

_pool = None
if _can_fork:
    try:
        _pool = multiprocessing.get_context("fork").Pool(processes=_workers)
    except (OSError, ValueError):
        _pool = None

try:
    if _pool is not None:
        # Overlap check-closure-mutex and check-per-call-temp-files as non-daemonic subprocesses
        # (both use internal fork Pools), and overlap shared_root / ModelCheckTests inside _pool.
        _proc_closure = _spawn_sub_check("check_closure_mutex", "check-closure-mutex.py", _closure_roots) if ONLY != "synchronization" else None
        _proc_temp = _spawn_sub_check("check_per_call_temp_files", "check-per-call-temp-files.py", [root]) if ONLY != "synchronization" else None
        _fut_shared = _pool.apply_async(_scan_shared_root_task, (shared_root,)) if ONLY != "synchronization" else None
        _fut_tests = _pool.apply_async(_scan_model_check_tests_task, (tests,)) if not ONLY else None

        if _want_generic or _want_actors:
            _sorted_paths = sorted(walk_paths)
            _p1_chunk = max(64, (len(_sorted_paths) + _workers * 4 - 1) // (_workers * 4))
            _p1_chunks = [_sorted_paths[i:i + _p1_chunk] for i in range(0, len(_sorted_paths), _p1_chunk)]
            _p1_parts = _pool.map(_conc_pass1_chunk, _p1_chunks)
            for _gen_items, _act_set in _p1_parts:
                for _site, _decls in _gen_items:
                    for _name, _numbers in _decls.items():
                        generic_declared.setdefault(_name, []).extend(f"{_site}:{_n}" for _n in _numbers)
                actors.update(_act_set)

        _p2_chunk = max(64, (len(walk_paths) + _workers * 4 - 1) // (_workers * 4))
        _p2_chunks = [(walk_paths[i:i + _p2_chunk], generic_declared, actors) for i in range(0, len(walk_paths), _p2_chunk)]
        _p2_parts = _pool.map(_conc_pass2_chunk_with_state, _p2_chunks)

        _shared_hits = _fut_shared.get() if _fut_shared is not None else []
        _tests_hits = _fut_tests.get() if _fut_tests is not None else []
        _closure_hits = _collect_sub_check(_proc_closure, _run_closure_mutex_task, _script_dir, _closure_roots) if _proc_closure is not None else []
        _temp_hits = _collect_sub_check(_proc_temp, _run_per_call_temp_files_task, _script_dir, [root]) if _proc_temp is not None else []
    else:
        if _want_generic or _want_actors:
            for _gen_items, _act_set in [_conc_pass1_chunk(sorted(walk_paths))]:
                for _site, _decls in _gen_items:
                    for _name, _numbers in _decls.items():
                        generic_declared.setdefault(_name, []).extend(f"{_site}:{_n}" for _n in _numbers)
                actors.update(_act_set)
        _p2_parts = [_conc_pass2_chunk(walk_paths)]
        _shared_hits = _scan_shared_root_task(shared_root)
        _tests_hits = _scan_model_check_tests_task(tests)
        _closure_hits = _run_closure_mutex_task(_script_dir, _closure_roots) if ONLY != "synchronization" else []
        _temp_hits = _run_per_call_temp_files_task(_script_dir, [root]) if ONLY != "synchronization" else []
finally:
    if _pool is not None:
        _pool.close()
        _pool.join()

caller_counts = {}
for _out_lines, _cf, _cc in _p2_parts:
    for _line in _out_lines:
        print(_line)
    failures += _cf
    caller_counts.update(_cc)

for _msg, _src in _shared_hits:
    print(_msg)
    print(_src)
    failures += 1

for _msg, _src in _tests_hits:
    print(_msg)
    print(_src)
    failures += 1

for finding in _closure_hits:
    print(f"concurrency: {finding}")
    failures += 1

for finding in _temp_hits:
    print(f"concurrency: {finding}")
    failures += 1

# A pending file with fewer hits than its count (fixed, maybe by another PR) is a note, never a failure:
# lower its count, or drop it at zero, in caller-isolated-blocking-pending.json.
for key, count in sorted(CALLER_PENDING.items()) if not ONLY else []:
    if caller_counts.get(key, 0) < count:
        print(f"check-concurrency: note: {key} has {caller_counts.get(key, 0)} caller-isolated blocking call(s), "
              f"pending lists {count}; lower it in scripts/cmux-next/caller-isolated-blocking-pending.json")
for key, count in sorted(SYSTEM_SERVICE_PENDING.items()) if not ONLY else []:
    if caller_counts.get(SERVICE_COUNT + key, 0) < count:
        print(f"check-concurrency: note: {key} asks a macOS service directly {caller_counts.get(SERVICE_COUNT + key, 0)} time(s), "
              f"pending lists {count}; lower it in SYSTEM_SERVICE_PENDING")

if failures:
    print(f"check-concurrency: {failures} violation(s). Fix the blocking call, or add a reviewed "
          "`// concurrency-allow: <reason>` when it provably never runs on the main thread. "
          "Idle-wakeup hits need an event-driven wait or a reviewed `// wakeup-allow: <reason>` "
          "(plans/cmux-next/idle-wakeups.md). Caller-isolated hits need `@concurrent`, `work.run(_, mayBlock:)` "
          "or a reviewed `// caller-isolation-allow: <reason>` (skills/cmux-architecture/references/main-thread-model.md).")
    sys.exit(1)
print("check-concurrency: ok")
PY
