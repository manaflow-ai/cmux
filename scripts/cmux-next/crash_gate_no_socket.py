"""What the crash gate says when the app's debug socket never answers (crash-ends-app-gate.py).

The app binds its control socket only after its first window frame (ControlService.startAfterFirstFrame,
AppControl.start). Run 46310537586 (feat-cmux-next e0aec5e871, runner cmux-austin-mini-1-glaeda-5): both
launches sat in NSApplication.run's event wait for 180 s with no socket; the next three runs of the same
job on other runners passed. The old message, "debug socket never answered (a Debug build is required)",
read as a code red and no one owned it. This names what the evidence shows: an app alive and idle on its
main thread that never drew its first frame is an infra (display or login session) failure of that runner.
"""

INFRA_DISPLAY = "infra/display"

# A main thread parked here is idle: waiting for an event, not stuck in app code.
IDLE_FRAMES = ("__CFRunLoopServiceMachPort", "_BlockUntilNextEventMatchingListInMode", "mach_msg2_trap")


def idle_in_run_loop(stack: str) -> bool:
    """True when the sampled main thread is parked in the run loop's event wait."""
    return "NSApplication run" in stack and any(frame in stack for frame in IDLE_FRAMES)


def no_socket_message(kind: str, sock: str, sock_state: str, moved: str, moved_state: str, alive: bool,
                      reply, stack: str, runner: str) -> str:
    """The gate's failure line for a launch whose debug socket never answered."""
    where = f"runner {runner or 'unknown (RUNNER_NAME unset)'}"
    tail = f"{sock} is {sock_state}, {moved} is {moved_state}, alive={alive}, last reply {reply}"
    if alive and stack and idle_in_run_loop(stack):
        head = (f"{kind}: {INFRA_DISPLAY}: the app's first frame never drew on {where}, so it never bound its debug "
                f"socket (it binds after the first frame); its main thread sat idle in the run loop, not in app "
                f"code. Check that runner's display and login session; a rerun on another runner reads the code")
    elif not alive:
        head = f"{kind}: the app exited before its debug socket answered on {where} (see app-{kind}.log)"
    else:
        head = (f"{kind}: the app's debug socket never answered on {where} and its main thread was busy, not idle "
                f"(a launch hang in app code, or not a Debug build)")
    return head + "; " + tail + (f"\n  main thread (no-socket-{kind}.txt):\n{stack}" if stack else "")


def is_infra_display(failure) -> bool:
    """True when a gate failure line is the no-socket infra/display verdict (no_socket_message's idle branch)."""
    return bool(failure) and f": {INFRA_DISPLAY}: " in failure.split("\n", 1)[0]


def run_with_display_retry(run, kind: str, wake, log=print):
    """Run one crash kind; when it fails as infra/display, wake the display and launch it once more.

    Run 47216512297 (feat-cmux-next 5d653d61bb, runner ultra2-glaeda-14): the frozen launch's first frame never
    drew in 180 s and the gate went red as code with no owner, while the exception launch on the same runner
    passed minutes before. A display that slept between launches reads as infra, not code; one relaunch after a
    user-activity wake tells the two apart. A second infra/display failure stays red, with both lines kept.
    """
    wake()
    failure = run(kind)
    if not is_infra_display(failure):
        return failure
    log(f"crash-ends-app-gate: {kind}: {INFRA_DISPLAY} on the first launch; waking the display and launching once more",
        flush=True)
    wake()
    again = run(kind)
    if again is None:
        log(f"crash-ends-app-gate: {kind}: the relaunch passed; the first launch was {INFRA_DISPLAY}, not the code",
            flush=True)
        return None
    return again + "\n  (first launch, before the relaunch): " + failure.split("\n", 1)[0]
