
# cmux: each terminal's own history (classic's CMUX_HISTORY_FILE, cmux#13766),
# layered on the shell's own. The daemon names a file per terminal in
# $CMUX_HISTORY_FILE (cmux-tui terminal_history.rs), kept with the terminal
# across daemon restarts and reboots and removed once it is closed for good;
# an incognito terminal gets none. HISTFILE is left alone, so a new terminal
# recalls global history and every command still reaches the global file.
# Alongside it, each command is appended to this terminal's file; when the
# terminal starts again and finds entries there, they are read on top of
# global history, so Up recalls what was typed in this terminal first.
# `history -r` entries are not new to this session, so bash's exit-time save
# never writes them back globally. With HISTFILE unset, empty or /dev/null
# nothing is kept. The daemon's integration and the app's layer
# (Resources/cmux-cli-path/bash/cmux-cli-path.bash) both source this file
# after the startup files; the first registers the hook.
#
# Nothing forks per prompt, as in Ghostty's own hook (ghostty.bash): bash 5.3
# reads the last entry with `${ ...; }`, which runs in this shell; older bash
# writes it to a scratch file beside the terminal's own (in the daemon's
# private directory) and reads it back with builtins.
if [[ -z "${_cmux_tui_history_registered-}" ]]; then
  if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 3) )); then
    # eval keeps older bash from parsing the syntax.
    builtin eval '_cmux_tui_history_entry() {
      _cmux_tui_history_entry=${ HISTTIMEFORMAT= builtin history 1; }
    }'
  else
    _cmux_tui_history_entry() {
      _cmux_tui_history_entry=""
      { HISTTIMEFORMAT= builtin history 1 >|"$CMUX_HISTORY_FILE.last"; } 2>/dev/null || builtin return 0
      IFS= builtin read -r -d '' _cmux_tui_history_entry <"$CMUX_HISTORY_FILE.last"
    }
  fi
fi
_cmux_tui_history_prompt() {
  builtin local ret=$?
  if [[ -z "${CMUX_HISTORY_FILE:-}" || -z "${HISTFILE:-}" || "$HISTFILE" == /dev/null ]]; then
    builtin return "$ret"
  fi
  if [[ -z "${_cmux_tui_history_initialized:-}" ]]; then
    _cmux_tui_history_initialized=1
    # A freed terminal's new shell got its saved list back already
    # (shell-state.bash); that list holds this terminal's lines.
    if [[ -z "${_cmux_tui_state_restored_history:-}" && -s "$CMUX_HISTORY_FILE" ]]; then
      builtin local limit="${HISTFILESIZE:-500}"
      if [[ "$limit" =~ ^[0-9]+$ ]] && (( limit > 0 )); then
        builtin local -a lines
        builtin mapfile -t lines <"$CMUX_HISTORY_FILE"
        # `>|` so noclobber does not refuse to rewrite this file and print
        # an error on every restart (cmux#26514).
        if (( ${#lines[@]} > limit )); then
          builtin printf '%s\n' "${lines[@]: -limit}" >|"$CMUX_HISTORY_FILE"
        fi
      fi
      builtin history -r "$CMUX_HISTORY_FILE"
    fi
    # Anything already in the list came from a file, not from this
    # terminal's prompt; start recording after it.
    _cmux_tui_history_entry
    [[ "$_cmux_tui_history_entry" =~ ^\ *([0-9]+) ]] && _cmux_tui_history_last="${BASH_REMATCH[1]}"
    builtin return "$ret"
  fi
  _cmux_tui_history_entry
  # A command HISTCONTROL or HISTIGNORE dropped leaves the last number
  # unchanged, so nothing the shell refused to keep is recorded here.
  [[ "$_cmux_tui_history_entry" =~ ^\ *([0-9]+)\*?\ \ (.*)$ ]] || builtin return "$ret"
  [[ "${BASH_REMATCH[1]}" != "${_cmux_tui_history_last:-}" ]] || builtin return "$ret"
  _cmux_tui_history_last="${BASH_REMATCH[1]}"
  builtin local line="${BASH_REMATCH[2]}"
  while [[ "$line" == *$'\n' ]]; do line="${line%$'\n'}"; done
  builtin printf '%s\n' "$line" >>"$CMUX_HISTORY_FILE"
  builtin return "$ret"
}
if [[ "$-" == *i* && -n "${CMUX_HISTORY_FILE-}" && -z "${_cmux_tui_history_registered-}" ]]; then
  _cmux_tui_history_registered=1
  # Registered as the agent-shim hook is (agent-shims.bash): bash-preexec's
  # precmd list when it is loaded, else PROMPT_COMMAND (an array from 5.1).
  # A freed terminal's restored PROMPT_COMMAND (shell-state.bash) has it.
  if [[ " ${PROMPT_COMMAND[*]-} ${precmd_functions[*]-} " == *_cmux_tui_history_prompt* ]]; then
    :
  elif [[ -n "${bash_preexec_imported-}${__bp_imported-}" ]]; then
    precmd_functions+=(_cmux_tui_history_prompt)
  elif (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )) \
    && [[ ${PROMPT_COMMAND@a} == *a* ]]; then
    PROMPT_COMMAND+=("_cmux_tui_history_prompt 2>/dev/null")
  elif [[ -z "${PROMPT_COMMAND-}" ]]; then
    PROMPT_COMMAND="_cmux_tui_history_prompt 2>/dev/null"
  else
    [[ "${PROMPT_COMMAND}" =~ (\;[[:space:]]*|$'\n')$ ]] || PROMPT_COMMAND+=";"
    PROMPT_COMMAND+="_cmux_tui_history_prompt 2>/dev/null"
  fi
fi
