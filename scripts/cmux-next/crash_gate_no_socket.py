"""What the crash gate says when the app's debug socket never answers (crash-ends-app-gate.py).

The app binds its control socket only after its first window frame (ControlService.startAfterFirstFrame,
AppControl.start). Run 46310537586 (feat-cmux-next e0aec5e871, runner cmux-austin-mini-1-glaeda-5): both
launches sat in NSApplication.run's event wait for 180 s with no socket; the next three runs of the same
job on other runners passed. The old message, "debug socket never answered (a Debug build is required)",
read as a code red and no one owned it. This names what the evidence shows: an app alive and idle on its
main thread that never drew its first frame is an infra (display or login session) failure of that runner.
"""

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
        head = (f"{kind}: infra/display: the app's first frame never drew on {where}, so it never bound its debug "
                f"socket (it binds after the first frame); its main thread sat idle in the run loop, not in app "
                f"code. Check that runner's display and login session; a rerun on another runner reads the code")
    elif not alive:
        head = f"{kind}: the app exited before its debug socket answered on {where} (see app-{kind}.log)"
    else:
        head = (f"{kind}: the app's debug socket never answered on {where} and its main thread was busy, not idle "
                f"(a launch hang in app code, or not a Debug build)")
    return head + "; " + tail + (f"\n  main thread (no-socket-{kind}.txt):\n{stack}" if stack else "")
