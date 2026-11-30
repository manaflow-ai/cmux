# Counts the GitHub Actions jobs running on this host now, from `ps -eo pid=,ppid=,args=`.
#
# A job is a Runner.Worker process whose parent is a live Runner.Listener: the listener starts one worker a job
# and that worker exits with it. `pgrep -c -f 'Runner\.Worker'` counted every process whose command line held
# the name, and in batch 46515698998 (2026-11-30) it said 13, 5, 4 and 3 on pool VMs that run one or two
# runners (cmux-runner-pool-c1a-0239 runs one). Each of those shards sized itself to 2 of 8 CPUs, rendered with
# 2 workers and ran past its 20-minute step limit: 5 of the batch's 10 red shards.
#
# Prints "JOBS STRAYS": JOBS is the live count (0 when ps shows no listener, as in a container), STRAYS the
# Runner.Worker processes with no live listener parent, for the log.
{
  pid = $1; ppid = $2; cmd = $3
  sub(/.*\//, "", cmd)
  if (cmd == "Runner.Listener") listener[pid] = 1
  else if (cmd == "Runner.Worker") worker[pid] = ppid
}
END {
  jobs = 0; strays = 0
  for (w in worker) {
    if (worker[w] in listener) jobs++
    else strays++
  }
  print jobs, strays
}
