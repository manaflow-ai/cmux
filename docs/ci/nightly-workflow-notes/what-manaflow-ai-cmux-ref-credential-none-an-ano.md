# nightly.yml: what="manaflow-ai/cmux $ref (credential: none, an anonymous read of the public repo with the job hea

Two git tries, each cut at 50 s (one proxy reset killed nightly-next preflight, run 48300974528), then
GitHub's codeload tarball over curl, a second route: in run 48488239188 all three
git tries stalled on one runner.
Every miss names the ref and the credential; a ref GitHub says is not there fails at once, never retried.
