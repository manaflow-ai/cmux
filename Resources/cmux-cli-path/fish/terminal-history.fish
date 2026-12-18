# cmux: each terminal's own history (classic's CMUX_HISTORY_FILE, cmux#13766),
# layered on fish's own. The daemon names a file per terminal in
# $CMUX_HISTORY_FILE (cmux-tui terminal_history.rs), kept with the terminal
# across daemon restarts and reboots and removed once it is closed for good;
# an incognito terminal gets none. fish's own history is left alone: every
# command still reaches it. Alongside it, each command line is appended to
# this terminal's file; when the terminal starts again and finds entries
# there, they are added on top of fish's history at the first prompt, so Up
# recalls what was typed in this terminal first (fish keeps one copy of a
# repeated command, at its newest place). Private mode, or an empty
# fish_history, keeps nothing. The daemon's integration and the app's layer
# (vendor_conf.d/cmux-cli-path.fish) both source this file; the first
# registers the hooks. Only builtins run: nothing forks.
if status is-interactive; and set -q CMUX_HISTORY_FILE; and test -n "$CMUX_HISTORY_FILE"; and not set -q __cmux_tui_history_registered
    set -g __cmux_tui_history_registered 1

    function __cmux_tui_history_off
        test -n "$fish_private_mode"; and return 0
        set -q fish_history; and test -z "$fish_history"; and return 0
        return 1
    end

    # Once, at the first prompt: after config.fish, which may turn history off.
    function __cmux_tui_history_restore --on-event fish_prompt
        functions -e __cmux_tui_history_restore
        __cmux_tui_history_off; and return
        test -s "$CMUX_HISTORY_FILE"; or return
        set -l text
        builtin read -z text <$CMUX_HISTORY_FILE; or return
        set -l lines (string split -n \n -- $text)
        # The file keeps the newest 1000 lines.
        if test (count $lines) -gt 1000
            set lines $lines[-1000..-1]
            printf '%s\n' $lines >$CMUX_HISTORY_FILE
        end
        # `history append` (fish 4.0) adds without running; an older fish
        # has none, and keeps only the recording below.
        for line in $lines
            builtin history append -- $line 2>/dev/null; or break
        end
    end

    function __cmux_tui_history_record --on-event fish_postexec
        __cmux_tui_history_off; and return
        set -l line $argv[1]
        # One entry per line: a multi-line command is not kept here.
        string match -qr -- '\n' $line; and return
        # fish keeps no command that starts with a space; nor does this.
        string match -qr -- '^\s' $line; and return
        string length -q -- (string trim -- $line); or return
        printf '%s\n' $line >>$CMUX_HISTORY_FILE
    end
end
