On the marker path (a published tree with no marker yet) this job can
wait in its key's concurrency group while another run of the key tests
it, or queue while another run marks it. It asks R2 again now that it
has a runner and skips the tests when the tree has its marker under
both keys; before, it ran them again. The key step still runs, so
publish-tree-tested (a no-op
on a marked tree) and request-nightly-next go ahead. Only a push to a
branch other than main on a tree another run published (tree_ready,
unmarked): main and a dispatch test what they build. A failed read
tests.
