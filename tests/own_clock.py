"""own_sleep: patch one module's time.sleep, never the process-wide one.

`mock.patch.object(mod.time, "sleep")` replaces the `sleep` of the one `time` module, for every module and thread in
the process: a subprocess.Popen.wait(timeout=) poll (0.001, 0.002 ...), a worker thread or a library's back-off then
lands in the test's fake, and a test that reads the recorded sleeps fails under load (cmux-infra#4668: [0.001] in a list
that had to be empty, 1 run in 3). own_sleep(mod, ...) gives MOD its own `time` for the patch's life, a copy of the
module it had with `sleep` replaced, so only MOD's sleeps are recorded.

    with own_sleep(mod) as nap: ...                      nap is a MagicMock, as mock.patch.object would yield
    with own_sleep(mod, side_effect=naps.append): ...    MagicMock keywords (side_effect=, return_value=)
    with own_sleep(mod, fake): ...                       a callable of your own, yielded as is

The copy is taken on entry, so a patch of mod.time.monotonic made before it (outside) is carried over, and one made
after it (inside) patches the copy only. tools/shared_sleep_lint.py is its detector; docs/handbook/shared-sleep-patch.md
is the pattern page.

ends_within(bound, call): a deadline proved by a join, not by an elapsed-time assert (tools/test_timing_asserts.py).
CALL runs on a thread that must end within BOUND seconds; its value comes back, and what it raised is raised again.

    got = ends_within(10, lambda: tool.run(...))         AssertionError if still running at 10 s
"""
import threading
import types
from unittest import mock

_DEFAULT = object()


class own_sleep:
    def __init__(self, module, new=_DEFAULT, attr="time", **mock_kwargs):
        if new is not _DEFAULT and mock_kwargs:
            raise TypeError("own_sleep: pass a fake or MagicMock keywords, not both")
        self.module, self.attr, self.new, self.mock_kwargs = module, attr, new, mock_kwargs
        self._patch = None

    def __enter__(self):
        fake = mock.MagicMock(**self.mock_kwargs) if self.new is _DEFAULT else self.new
        current = getattr(self.module, self.attr)
        clock = types.SimpleNamespace(**{n: getattr(current, n) for n in dir(current) if not n.startswith("__")})
        clock.sleep = fake
        self._patch = mock.patch.object(self.module, self.attr, clock)
        self._patch.__enter__()
        return fake

    def __exit__(self, *exc):
        patch, self._patch = self._patch, None
        return patch.__exit__(*exc)

    # mock.patch's start()/stop(), for a test that starts its patches in setUp and stops them with addCleanup
    def start(self):
        return self.__enter__()

    def stop(self):
        return self.__exit__(None, None, None)


def ends_within(bound: float, call):
    """CALL() on a daemon thread joined for BOUND seconds: its value, or what it raised raised again here. A call
    still running at BOUND fails the test (AssertionError), with the deadline under test as the bound."""
    got: dict = {}

    def run() -> None:
        try:
            got["value"] = call()
        except BaseException as err:  # noqa: BLE001  handed back to the caller's thread
            got["error"] = err
    worker = threading.Thread(target=run, daemon=True, name="ends-within")
    worker.start()
    worker.join(bound)
    if worker.is_alive():
        raise AssertionError(f"still running past its {bound:g} s deadline")
    if "error" in got:
        raise got["error"]
    return got.get("value")
