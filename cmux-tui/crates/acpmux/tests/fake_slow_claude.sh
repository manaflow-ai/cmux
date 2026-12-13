#!/bin/sh
# A `claude` for tests/probe_lifetime.rs. Started as a live model probe
# (`--no-session-persistence`, `live_models::claude::args`), it never answers
# and runs its real work in a grandchild, as a launcher script does
# (`exec env ... sr2 claude`): it opens the FIFO $FAKE_PROBE_FIFO, which only
# it and its grandchild hold, writes both pids on one line, then waits. The
# test reads the FIFO to its end, which comes when both have exited. Any other
# start (a version or sign-in check) answers at once and leaves the FIFO alone.
case " $* " in
*" --no-session-persistence "*) ;;
*) echo "2.1.0 (Claude Code)"; exit 0 ;;
esac
exec 3>"$FAKE_PROBE_FIFO"
sleep 600 &
echo "$$ $!" >&3
exec sleep 600
