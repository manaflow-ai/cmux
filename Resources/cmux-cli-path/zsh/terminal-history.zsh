
# cmux: each terminal's own history (classic's CMUX_HISTORY_FILE, cmux#13766),
# layered on the shell's own. The daemon names a file per terminal in
# $CMUX_HISTORY_FILE (cmux-tui terminal_history.rs), kept with the terminal
# across daemon restarts and reboots and removed once it is closed for good;
# an incognito terminal gets none. HISTFILE is left alone, so a new terminal
# recalls global history and every command still reaches the global file.
# Alongside it, each command is appended to this terminal's file; when the
# terminal starts again and finds entries there, they are read on top of
# global history, so Up recalls what was typed in this terminal first. With
# HISTFILE unset, empty or /dev/null, or SAVEHIST unset or zero, zsh keeps
# nothing, and neither does this. The daemon's integration and the app's
# layer (Resources/cmux-cli-path/zsh/.zshenv) both source this file; the
# first registers the hook. Nothing forks: the last entry comes from
# $history and $HISTCMD (in precmd, the number the next command gets).
_cmux_tui_history_precmd() {
    [[ -n "${CMUX_HISTORY_FILE:-}" && -n "${HISTFILE:-}" && "$HISTFILE" != /dev/null ]] || builtin return 0
    (( ${SAVEHIST:-0} > 0 )) || builtin return 0
    builtin local -i number=$(( HISTCMD - 1 ))
    builtin local line="${history[$number]-}"
    if [[ -z "${_cmux_tui_history_initialized:-}" ]]; then
        builtin typeset -g _cmux_tui_history_initialized=1
        # A freed terminal's new shell got its saved list back already
        # (shell-state.zsh); that list holds this terminal's lines.
        if [[ -z "${_cmux_tui_state_restored_history:-}" && -s "$CMUX_HISTORY_FILE" ]]; then
            builtin local -a lines
            lines=("${(@f)$(<"$CMUX_HISTORY_FILE")}")
            if (( ${#lines} > SAVEHIST )); then
                builtin print -rl -- "${(@)lines[-SAVEHIST,-1]}" >| "$CMUX_HISTORY_FILE"
            fi
            builtin fc -R "$CMUX_HISTORY_FILE"
            number=$(( HISTCMD - 1 ))
            line="${history[$number]-}"
        fi
        # Anything already in the list came from a file, not from this
        # terminal's prompt; start recording after it.
        builtin typeset -g _cmux_tui_history_last="$number" _cmux_tui_history_last_line="$line"
        builtin return 0
    fi
    # The same entry as at the last prompt: nothing new (an empty line, or a
    # command zsh did not keep, such as a duplicate under hist_ignore_dups).
    # hist_ignore_space keeps a line that starts with a space under the same
    # number until the next command replaces it, so the text is compared too.
    [[ -n "$line" ]] || builtin return 0
    [[ "$number" != "${_cmux_tui_history_last:-}" || "$line" != "${_cmux_tui_history_last_line-}" ]] || builtin return 0
    builtin typeset -g _cmux_tui_history_last="$number" _cmux_tui_history_last_line="$line"
    # A line that starts with a space was never meant to be kept.
    [[ -o hist_ignore_space && "$line" == ' '* ]] && builtin return 0
    # A multi-line command is written as zsh writes it: each line break
    # escaped, so `fc -R` reads it back as one entry. `>>|` appends even
    # under noclobber, which refuses to create the file with a plain `>>`
    # and prints an error after every command (cmux#26514).
    builtin print -r -- "${line//$'\n'/\\$'\n'}" >>| "$CMUX_HISTORY_FILE"
}
if [[ -o interactive && -n "${CMUX_HISTORY_FILE-}" && -z "${_cmux_tui_history_registered-}" ]]; then
    builtin typeset -g _cmux_tui_history_registered=1
    builtin zmodload -F zsh/parameter p:history 2>/dev/null
    builtin typeset -ag precmd_functions
    precmd_functions=("${(@)precmd_functions:#_cmux_tui_history_precmd}" _cmux_tui_history_precmd)
fi
