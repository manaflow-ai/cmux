# nightly.yml: ci-infra-overlay-bound-and-cache

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

The bound kills the whole process group: run 48627729652's alarm killed only the git it exec'd, and the
fetch and remote-https it had started outlived the step (refuse_stray_processes.py failed the job).
One download per runner per ci-infra/stable commit, not per job (Leo: "it downloads EVEYR SINGLE TIME").
The key is the commit GitHub names for the ref (ls-remote: refs only, no objects); a frozen pin is its own key.
Only a git fetch whose checkout is that commit fills the cache, so an entry is that commit's tree. The source
stays outside the workspace: the in-tree scripts/ci is a stale copy with no nightly-steps (#79754, #79977).
