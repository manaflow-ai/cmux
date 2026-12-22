title: Automatic cleanup leaves your own worktrees and clones alone
category: fixed
docs: https://cmux.com/next/docs/settings

Automatic cleanup now removes only git worktrees cmux made, however full the disk is. Clones, and worktrees you made by hand or with another tool, stay until you remove them.
