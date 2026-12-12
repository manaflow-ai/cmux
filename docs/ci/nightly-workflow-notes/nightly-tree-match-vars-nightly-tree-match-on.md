# nightly.yml: NIGHTLY_TREE_MATCH: ${{ vars.NIGHTLY_TREE_MATCH || 'on' }}

The app and every bundled binary come from one commit's cmux-tui tree (resolve-tree-pending.sh, require-app-cmux-tui-tree.sh); off: the older-tree fallback.
