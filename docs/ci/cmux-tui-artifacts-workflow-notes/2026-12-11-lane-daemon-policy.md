A lane-branch push publishes its tree without the cmux_next_ daemon
tests (source.json daemonTests "separate", no daemon-tests marker):
they queued on the minis' shared side lane for every branch push,
while the trees that gate a merge are tested by the pull request's own
run and its cmux-tui-pin-* merge tree. feat-cmux-next, main,
cmux-tui-pin-* and next-batch/* pushes, pull requests and dispatches
still run them, and so does a push whose head commit carries the
trailer `Cmux-Daemon-Tests: run`. A testing run that finds a tree
published without the marker runs them and writes it.
