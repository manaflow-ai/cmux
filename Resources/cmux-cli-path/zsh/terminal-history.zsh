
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
# first registers the hook.
_cmux_tui_history_precmd() {
    [[ -n "${CMUX_HISTORY_FILE:-}" && -n "${HISTFILE:-}" && "$HISTFILE" != /dev/null ]] || builtin return 0
    (( ${SAVEHIST:-0} > 0 )) || builtin return 0
    builtin local entry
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
        fi
        # Anything already in the list came from a file, not from this
        # terminal's prompt; start recording after it.
        entry="$(builtin fc -l -1 2>/dev/null)"
        [[ "$entry" =~ '^ *([0-9]+)' ]] && builtin typeset -g _cmux_tui_history_last="$match[1]"
        builtin return 0
    fi
    entry="$(builtin fc -l -1 2>/dev/null)"
    [[ "$entry" =~ '^ *([0-9]+)\*? +(.*)$' ]] || builtin return 0
    [[ "$match[1]" != "${_cmux_tui_history_last:-}" ]] || builtin return 0
    builtin typeset -g _cmux_tui_history_last="$match[1]"
    # hist_ignore_space leaves the last such line in the list until the next
    # command; it was never meant to be kept, so it is not recorded either.
    builtin local line="$(builtin fc -ln -1 2>/dev/null)"
    [[ -o hist_ignore_space && "$line" == ' '* ]] && builtin return 0
    # `>>|` appends even under noclobber, which refuses to create the file
    # with a plain `>>` and prints an error after every command (cmux#26514).
    builtin print -r -- "$line" >>| "$CMUX_HISTORY_FILE"
}
if [[ -o interactive && -n "${CMUX_HISTORY_FILE-}" && -z "${_cmux_tui_history_registered-}" ]]; then
    builtin typeset -g _cmux_tui_history_registered=1
    builtin typeset -ag precmd_functions
    precmd_functions=("${(@)precmd_functions:#_cmux_tui_history_precmd}" _cmux_tui_history_precmd)
fi
