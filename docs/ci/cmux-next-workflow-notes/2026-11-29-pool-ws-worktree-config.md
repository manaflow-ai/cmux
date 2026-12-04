# 2026-11-29-pool-ws-worktree-config

Above the step `Pool mirror: Checkout` (before `git config --unset-all extensions.worktreeConfig`) in `.github/workflows/cmux-next.yml`.

`git sparse-checkout disable` (another job on this VM) moves sparsity into config.worktree, which overrides the core.sparseCheckout this step writes: keep .git/config the only config.
