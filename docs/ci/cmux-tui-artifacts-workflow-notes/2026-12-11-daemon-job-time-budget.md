60 was the green run's whole length: job 137409209815 (7d439038, 2026-11-23,
cmux-runner-pool) took 59:56: setup 11 min (runner 2:20, checkout 2,
supersede check 1:40, Zig packages 2:16), the test compile 22:40 on a
partial cache hit (18 min of it the cmux-tui and cmux-tui-core lib test
builds), the tests 15:04 (open_file_limit 293 s, cli 196 s, idle_wakeups
78 s), the cargo cache save 9:35. The next testing run, job 137459375926,
restored no cargo cache (4 s) and was cut at 60 with cargo test 47:39 in,
and a cut job never saves its cache, so the next run compiles cold and is
cut the same way: the feat-cmux-next channel stayed at 7d439038
(cmuxterm-hq#20161). 90 holds a cold compile; cargo test has its own bound
below, so a cut test step still leaves time to save what it compiled.
