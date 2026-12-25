"""The Codex emulator: a credit-free Codex for cmux stress tests (README.md beside this folder).

  core.py       the one-thread event loop, seeded random numbers, the turn tasks
  turns.py      threads, turns, and the item vocabulary a scenario speaks (say, run, edit, spawn, ask)
  scenarios.py  what a prompt makes this Codex do, and its knobs
  content.py    the words, paths, commands and diffs a scenario writes
  engine.py     a Codex session: threads, turns, goals, subagents, the hooks each wire fills in
  appserver.py  Codex's app-server JSON-RPC (what acpmux bridges for every real Codex chat)
  acp.py        ACP straight out (the updates cmux's codex translator makes)
  tui.py        the terminal Codex: screen, title, hooks, notify, approvals
  hooks.py      Codex's config overrides, hooks.json and the hook runner
  rollout.py    Codex's session record, written only into an emulator CODEX_HOME
  cli.py        Codex's command line
"""
