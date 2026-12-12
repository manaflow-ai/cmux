# apt-get bounds and the dpkg lock (cmux-next generated files, Linux)

Moved from the apt step's comment to keep cmux-next.yml under the size margin (tests/test_ci_workflow_file_size.py).

Each update is bounded at 80 s and each install at 150 s. `timeout` kills apt-get but not the dpkg it started, so a
cut install leaves dpkg running with the lock: on 2026-12-06 tries 2 and 3 failed at once with "Could not get lock
/var/lib/dpkg/lock. It is held by process 184 (dpkg)" and base went red on "cmux-next generated files".
DPkg::Lock::Timeout makes the next try wait for that dpkg to finish.
