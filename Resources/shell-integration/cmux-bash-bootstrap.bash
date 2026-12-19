# cmux bash prompt bootstrap.
#
# macOS ships /bin/bash 3.2, where Ghostty's automatic bash integration is
# unsupported and HOME-based wrapper startup is not reliable. cmux instead
# exports this script as PROMPT_COMMAND so it runs once on the first interactive
# prompt: it sources cmux's bash integration and then hands control to
# _cmux_prompt_command.
#
# COMPOSE, don't clobber. A user's startup files may have appended their own
# command to PROMPT_COMMAND *after* this bootstrap before the first prompt --
# most notably `eval "$(starship init bash)"`, which appends starship_precmd.
# We must remove only this bootstrap and keep whatever the user appended, so
# hooks like starship_precmd keep running on every prompt instead of being wiped
# after the first one (https://github.com/manaflow-ai/cmux/issues/5164).
#
# How: strip everything up to and including the marker at the end of this script
# (the marker is the last occurrence, so the greedy ## match lands on it), which
# leaves exactly the user's appended tail. Then trim the leading separator and
# let cmux-bash-integration.bash's PROMPT_COMMAND merge prepend _cmux_prompt_command.
#
# This file is the single source of truth. Sources/GhosttyTerminalView.swift
# reads it (stripping these comments) and exports it as PROMPT_COMMAND, and
# tests/test_issue_5164_starship_prompt_composition.py exercises it.
#
# The welcome-banner token path (CMUX_SHOW_WELCOME_FILE) is moved into a
# shell-local variable first thing, so nothing the integration or later prompts
# start inherits it. bash has no earlier cmux hook: .bashrc runs before this
# bootstrap, so an `exec` there still inherits it, and the integration's token
# `rm` plus its tmux skip keep the banner from printing twice.
#
# Ghostty's bash integration is sourced here, while bash is already evaluating
# the first PROMPT_COMMAND, so the __ghostty_hook it appends is not read until
# the second prompt. The bootstrap calls it once itself, after
# _cmux_prompt_command as on every later prompt; otherwise the first prompt has
# no OSC 133 mark and the first command has no preexec hook in PS0, so it sends
# no title (https://github.com/manaflow-ai/cmux/issues/74656). Once only:
# released starship keeps this bootstrap in STARSHIP_PROMPT_COMMAND and evaluates
# it again on every prompt. Skipped when a user hook made PROMPT_COMMAND an
# exported array: ghostty.bash then appends a ";__ghostty_hook" element that
# never runs, so no later prompt would put the directory title back. Bash
# before 5.1 runs only the first element of an array, with the same result.
# Also skipped when a startup file sourced ghostty.bash itself: its hook is
# then queued behind this bootstrap and runs on this prompt anyway. Queued means
# the hook is a command of its own in what is left of PROMPT_COMMAND; its name
# as an argument of some other command does not count.
#
# INJECTION CONSTRAINT: the app and the test both drop full-line `#` comments and
# blank lines before exporting this as PROMPT_COMMAND (so users never see a wall
# of comments in $PROMPT_COMMAND). Such lines are bash comments anyway, so this is
# behavior-preserving -- but every executable line below must stand on its own and
# must not begin with `#` (no full-line comments interleaved in the body).
PROMPT_COMMAND="${PROMPT_COMMAND##*__cmux_bash_bootstrap_marker__}"
_CMUX_BOOTSTRAP_WELCOME_FILE="${CMUX_SHOW_WELCOME_FILE:-}"; unset CMUX_SHOW_WELCOME_FILE
while [[ "$PROMPT_COMMAND" == [[:space:]\;]* ]]; do PROMPT_COMMAND="${PROMPT_COMMAND#?}"; done
_cmux_ghostty_hook_queued=$'(^|[;&|({\n])[[:space:]]*__ghostty_hook([[:space:];&|)}<>]|$)'
for _cmux_prompt_entry in "${PROMPT_COMMAND[@]}"; do [[ "$_cmux_prompt_entry" =~ $_cmux_ghostty_hook_queued ]] && _CMUX_BASH_GHOSTTY_HOOK_PRIMED=1; done
if [[ "${CMUX_LOAD_GHOSTTY_BASH_INTEGRATION:-0}" == "1" && -n "${GHOSTTY_RESOURCES_DIR:-}" ]]; then
    _cmux_ghostty_bash="$GHOSTTY_RESOURCES_DIR/shell-integration/bash/ghostty.bash"
    [[ -r "$_cmux_ghostty_bash" ]] && source "$_cmux_ghostty_bash"
fi
if [[ "${CMUX_SHELL_INTEGRATION:-1}" != "0" && -n "${CMUX_SHELL_INTEGRATION_DIR:-}" ]]; then
    _cmux_bash_integration="$CMUX_SHELL_INTEGRATION_DIR/cmux-bash-integration.bash"
    [[ -r "$_cmux_bash_integration" ]] && source "$_cmux_bash_integration"
fi
# The bootstrap must be exported for its first evaluation, but the composed
# function names are shell-local and must not leak into child processes.
export -n PROMPT_COMMAND 2>/dev/null || true
unset _cmux_ghostty_bash _cmux_bash_integration _CMUX_BOOTSTRAP_WELCOME_FILE _cmux_ghostty_hook_queued _cmux_prompt_entry
if declare -F _cmux_prompt_command >/dev/null 2>&1; then _cmux_prompt_command; fi
if [[ -z "${_CMUX_BASH_GHOSTTY_HOOK_PRIMED:-}" ]] && declare -F __ghostty_hook >/dev/null 2>&1; then
    _CMUX_BASH_GHOSTTY_HOOK_PRIMED=1
    case "$(declare -p PROMPT_COMMAND 2>/dev/null)" in
        *'=";__ghostty_hook 2>/dev/null"'*) ;;
        "declare -a"*) (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )) && __ghostty_hook 2>/dev/null ;;
        *) __ghostty_hook 2>/dev/null ;;
    esac
fi
: __cmux_bash_bootstrap_marker__
