# Prompt admission waits for late host readoption

PR `manaflow-ai/cmux` for the acpmux agent-session daemon fixes a startup race where a prompt to a
chat already present in the store could be admitted while a host readoption was still discovering
that chat. The late recovery could then overwrite the prompt's freshly admitted turn.

- `Hub::wait_chat_adopted` now keeps listed chats behind the global adoption-ready gate when they
  are absent from the initial `adopting` set. Chats created after the store listing retain the
  immediate path, and adopted chats still return immediately.
- Regression test `a_listed_chat_waits_for_late_host_readoption_before_prompting` fails against the
  old condition on managed job `eb0670680ad7fb932ba83976` and passes with the fix on managed job
  `33f893009f839dc1afe59bf6`.
- The one-shot fleet scan `acpmux --json ls --all | jq -r '[.sessions[] | select((.lastError // "") | test("a turn is already running"; "i")) | .name] as $hits | "count=\($hits|length)", ($hits[])'` reports `count=0` after the change, matching the recorded baseline of `0`.
