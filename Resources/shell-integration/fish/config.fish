# cmux shell integration for fish
# Injected automatically, do not source manually.

set -l _cmux_integration_enabled 1
if set -q CMUX_SHELL_INTEGRATION; and test "$CMUX_SHELL_INTEGRATION" = 0
    set _cmux_integration_enabled 0
end

if test "$_cmux_integration_enabled" != 0
    set -g _CMUX_SEND_TOOL ""
    if command -sq ncat
        set -g _CMUX_SEND_TOOL ncat
    else if command -sq socat
        set -g _CMUX_SEND_TOOL socat
    else if command -sq nc
        set -g _CMUX_SEND_TOOL nc
    end

    set -g _CMUX_SHELL_ACTIVITY_LAST ""
    set -g _CMUX_PORTS_LAST_RUN 0
    set -g _CMUX_TTY_NAME ""
    set -g _CMUX_TTY_REPORTED 0
    set -g _CMUX_PWD_LAST_PWD ""
    set -g _CMUX_TMUX_PULL_SIGNATURE ""
    set -g _CMUX_TMUX_PUSH_SIGNATURE ""
    # Keep CMUX_SOCKET_CAPABILITY inherited; tmux's global environment is
    # readable by clients that were not started inside cmux.
    set -g _CMUX_TMUX_SYNC_KEYS \
        CMUX_BUNDLED_CLI_PATH \
        CMUX_BUNDLE_ID \
        CMUXD_UNIX_PATH \
        CMUXTERM_REPO_ROOT \
        CMUX_DEBUG_LOG \
        CMUX_LOAD_GHOSTTY_ZSH_INTEGRATION \
        CMUX_PORT \
        CMUX_PORT_END \
        CMUX_PORT_RANGE \
        CMUX_REMOTE_DAEMON_ALLOW_LOCAL_BUILD \
        CMUX_SHELL_INTEGRATION \
        CMUX_SHELL_INTEGRATION_DIR \
        CMUX_SOCKET_ENABLE \
        CMUX_SOCKET_MODE \
        CMUX_SOCKET_PATH \
        CMUX_SSH_ATTEMPT_ID \
        CMUX_TAB_ID \
        CMUX_TAG \
        CMUX_TERMINAL_LIFECYCLE_ID \
        CMUX_WORKSPACE_ID
    set -g _CMUX_TMUX_SURFACE_SCOPED_KEYS CMUX_HISTORY_FILE CMUX_PANEL_ID CMUX_SURFACE_ID

    function _cmux_tmux_sync_key_is_managed --argument-names candidate
        contains -- "$candidate" $_CMUX_TMUX_SYNC_KEYS
    end

    function _cmux_tmux_shell_env_signature
        set -l parts
        for key in $_CMUX_TMUX_SYNC_KEYS
            set -q $key; or continue
            test -n "$$key"; or continue
            set -a parts "$key=$$key"
        end
        string join \x1f -- $parts
    end

    # A published environment only matters to a running default tmux server;
    # skip the tmux client spawn on every prompt when none is running. tmux
    # ignores a TMUX_TMPDIR that does not resolve and falls back to /tmp.
    function _cmux_tmux_default_server_socket
        if not set -q _CMUX_TMUX_UID; or test -z "$_CMUX_TMUX_UID"
            if set -q EUID; and test -n "$EUID"
                set -g _CMUX_TMUX_UID "$EUID"
            else
                set -g _CMUX_TMUX_UID (id -u)
            end
        end
        set -l tmpdir /tmp
        if set -q TMUX_TMPDIR; and test -n "$TMUX_TMPDIR"; and test -e "$TMUX_TMPDIR"
            set tmpdir (string replace -r '/$' '' -- "$TMUX_TMPDIR")
        end
        printf '%s\n' "$tmpdir/tmux-$_CMUX_TMUX_UID/default"
    end

    function _cmux_tmux_default_server_running
        test -S (_cmux_tmux_default_server_socket)
    end

    function _cmux_tmux_publish_cmux_environment
        if set -q TMUX; and test -n "$TMUX"
            return 0
        end
        command -sq tmux; or functions -q tmux; or return 0
        set -l server_socket (_cmux_tmux_default_server_socket)
        test -S "$server_socket"; or return 0
        # An exited server can leave its socket behind. When tmux reports nothing
        # listening there, the marker records that socket as dead; a new server rebinds the socket,
        # which makes it newer than the marker. test exits 2 when -nt is not
        # supported, which keeps the old always-try behavior.
        set -l stale_marker "$server_socket.cmux-unreachable"
        if test -e "$stale_marker"
            test "$server_socket" -nt "$stale_marker" 2>/dev/null
            test $status -eq 1; and return 0
        end

        set -l signature (_cmux_tmux_shell_env_signature)
        test -n "$signature"; or return 0
        test "$signature" = "$_CMUX_TMUX_PUSH_SIGNATURE"; and return 0

        set -l tmux_args
        for key in $_CMUX_TMUX_SYNC_KEYS
            set -q $key; or continue
            test -n "$$key"; or continue
            if set -q tmux_args[1]
                set -a tmux_args ';'
            end
            set -a tmux_args set-environment -g "$key" "$$key"
        end
        for key in $_CMUX_TMUX_SURFACE_SCOPED_KEYS
            if set -q tmux_args[1]
                set -a tmux_args ';'
            end
            set -a tmux_args set-environment -gu "$key"
        end
        set -q tmux_args[1]; or return 0
        set -l tmux_error (tmux $tmux_args 2>&1 >/dev/null)
        if test $status -ne 0
            # Only a dead socket earns the marker; other failures retry.
            if string match -qr 'no server running|error connecting|Connection refused' -- "$tmux_error"
                printf '' 2>/dev/null >"$stale_marker"
            end
            return 0
        end
        set -g _CMUX_TMUX_PUSH_SIGNATURE "$signature"
    end

    function _cmux_tmux_refresh_cmux_environment
        set -q TMUX; and test -n "$TMUX"; or return 0
        command -sq tmux; or functions -q tmux; or return 0

        set -l did_change 0
        for key in $_CMUX_TMUX_SURFACE_SCOPED_KEYS
            if set -q $key
                set -e $key
                set did_change 1
            end
        end

        set -l output (tmux show-environment 2>/dev/null); or return 0
        set -l filtered
        for line in $output
            string match -q 'CMUX_*=*' -- "$line"; or continue
            set -l parts (string split -m 1 '=' -- "$line")
            _cmux_tmux_sync_key_is_managed "$parts[1]"; or continue
            set -a filtered "$line"
        end
        test (count $filtered) -gt 0; or return 0

        set -l signature (string join \x1e -- $filtered)
        if test "$signature" = "$_CMUX_TMUX_PULL_SIGNATURE"; and test "$did_change" = 0
            return 0
        end

        for line in $filtered
            set -l parts (string split -m 1 '=' -- "$line")
            set -l key "$parts[1]"
            set -l value "$parts[2]"
            if not set -q $key; or test "$$key" != "$value"
                set -gx $key "$value"
                set did_change 1
            end
        end

        set -g _CMUX_TMUX_PULL_SIGNATURE "$signature"
        if test "$did_change" = 1
            set -g _CMUX_TTY_REPORTED 0
            set -g _CMUX_SHELL_ACTIVITY_LAST ""
            set -g _CMUX_PWD_LAST_PWD ""
        end
    end

    function _cmux_tmux_sync_cmux_environment
        if set -q TMUX; and test -n "$TMUX"
            _cmux_tmux_refresh_cmux_environment
        else
            _cmux_tmux_publish_cmux_environment
        end
    end

    function _cmux_restore_scrollback_once
        set -l path "$CMUX_RESTORE_SCROLLBACK_FILE"
        test -n "$path"; or return 0
        set -e CMUX_RESTORE_SCROLLBACK_FILE
        set -l token (string replace -r '^.*/' '' -- "$path")
        set -l host (/bin/hostname)

        printf '\033]1337;CurrentDir=kitty-shell-cwd://%s/.cmux/session-scrollback-replay/%s/start\007' "$host" "$token"
        if test -r "$path"
            /bin/cat -- "$path" 2>/dev/null; or true
            /bin/rm -f -- "$path" >/dev/null 2>&1; or true
        end
        printf '\033]1337;CurrentDir=kitty-shell-cwd://%s/.cmux/session-scrollback-replay/%s/end\007' "$host" "$token"
        printf '\033]1337;CurrentDir=kitty-shell-cwd://%s%s\007' "$host" "$PWD"
    end
    _cmux_restore_scrollback_once

    # First-launch welcome banner. cmux passes the path of a one-shot token file
    # in CMUX_SHOW_WELCOME_FILE instead of typing `cmux welcome` into the first
    # workspace's shell, so the banner prints during startup and never lands in
    # shell history. Only the shell whose `rm` of the token succeeds prints it,
    # and never inside tmux, so children that inherited the variable cannot repeat it.
    function _cmux_show_welcome_once
        set -l token "$CMUX_SHOW_WELCOME_FILE"
        set -e CMUX_SHOW_WELCOME_FILE
        test -n "$token"; or return 0
        /bin/rm -- "$token" >/dev/null 2>&1; or return 0
        test -z "$TMUX"; or return 0
        set -l cli (string replace -r '/?shell-integration/?$' '' -- "$CMUX_SHELL_INTEGRATION_DIR")/bin/cmux
        if not test -x "$cli"
            set cli (command -s cmux)
        end
        test -n "$cli"; or return 0
        "$cli" welcome 2>/dev/null; or true
    end
    _cmux_show_welcome_once

    function _cmux_now
        if test -n "$EPOCHSECONDS"
            printf '%s\n' "$EPOCHSECONDS"
        else
            date +%s
        end
    end

    function _cmux_socket_is_unix
        test -n "$CMUX_SOCKET_PATH"; and test -S "$CMUX_SOCKET_PATH"
    end

    function _cmux_relay_cli_path
        if test -n "$CMUX_BUNDLED_CLI_PATH"; and test -x "$CMUX_BUNDLED_CLI_PATH"
            printf '%s\n' "$CMUX_BUNDLED_CLI_PATH"
            return 0
        end
        command -v cmux 2>/dev/null
    end

    function _cmux_socket_uses_remote_relay
        test -n "$CMUX_SOCKET_PATH"; or return 1
        string match -q '/*' -- "$CMUX_SOCKET_PATH"; and return 1
        string match -q '*:*' -- "$CMUX_SOCKET_PATH"; or return 1
        set -l relay_cli (_cmux_relay_cli_path)
        test -n "$relay_cli"
    end

    function _cmux_write_socket_payload --argument-names payload
        if set -q CMUX_SOCKET_CAPABILITY
            and test -n "$CMUX_SOCKET_CAPABILITY"
            and not string match -qr '[[:space:]]' -- "$CMUX_SOCKET_CAPABILITY"
            printf '_cmux_capability_v1 %s %s\n' "$CMUX_SOCKET_CAPABILITY" "$payload"
        else
            printf '%s\n' "$payload"
        end
    end

    function _cmux_send --argument-names payload
        test -n "$payload"; or return 0
        test -n "$CMUX_SOCKET_PATH"; or return 0
        if test -x /usr/bin/nc
            # Apple's -N takes a value, so use the bounded response-waiting form.
            _cmux_write_socket_payload "$payload" | /usr/bin/nc -w 1 -U "$CMUX_SOCKET_PATH" >/dev/null 2>&1; or true
            return 0
        end
        switch "$_CMUX_SEND_TOOL"
            case ncat
                _cmux_write_socket_payload "$payload" | ncat -w 1 -U "$CMUX_SOCKET_PATH" --send-only >/dev/null 2>&1
            case socat
                _cmux_write_socket_payload "$payload" | socat -T 1 - "UNIX-CONNECT:$CMUX_SOCKET_PATH" >/dev/null 2>&1
            case nc
                _cmux_write_socket_payload "$payload" | nc -N -U "$CMUX_SOCKET_PATH" >/dev/null 2>&1; or \
                    _cmux_write_socket_payload "$payload" | nc -w 1 -U "$CMUX_SOCKET_PATH" >/dev/null 2>&1
        end
    end

    # Fish cannot fork a function, so `_cmux_send ... &` runs in the foreground
    # and blocks every prompt on sequential socket round-trips. Background the
    # external transport pipeline directly and disown it so it neither blocks
    # the prompt nor accumulates in `jobs`.
    function _cmux_send_bg --argument-names payload
        test -n "$payload"; or return 0
        test -n "$CMUX_SOCKET_PATH"; or return 0
        if test -x /usr/bin/nc
            # Apple's -N takes a value, so use the bounded response-waiting form.
            _cmux_write_socket_payload "$payload" | /usr/bin/nc -w 1 -U "$CMUX_SOCKET_PATH" >/dev/null 2>&1 &
            disown $last_pid 2>/dev/null
            return 0
        end
        switch "$_CMUX_SEND_TOOL"
            case ncat
                _cmux_write_socket_payload "$payload" | ncat -w 1 -U "$CMUX_SOCKET_PATH" --send-only >/dev/null 2>&1 &
                disown $last_pid 2>/dev/null
            case socat
                _cmux_write_socket_payload "$payload" | socat -T 1 - "UNIX-CONNECT:$CMUX_SOCKET_PATH" >/dev/null 2>&1 &
                disown $last_pid 2>/dev/null
            case nc
                _cmux_write_socket_payload "$payload" | command sh -c 'IFS= read -r line || exit 0; printf "%s\n" "$line" | nc -N -U "$1" >/dev/null 2>&1 || printf "%s\n" "$line" | nc -w 1 -U "$1" >/dev/null 2>&1' _ "$CMUX_SOCKET_PATH" >/dev/null 2>&1 &
                disown $last_pid 2>/dev/null
        end
        return 0
    end

    function _cmux_json_escape --argument-names value
        set -l backslash "\\"
        set -l escaped_backslash "\\\\"
        set -l quote '"'
        set -l escaped_quote '\"'
        string replace -a "$backslash" "$escaped_backslash" -- "$value" \
            | string replace -a "$quote" "$escaped_quote" \
            | string replace -a (printf '\n') "\\n" \
            | string replace -a (printf '\r') "\\r" \
            | string replace -a (printf '\t') "\\t"
    end

    function _cmux_relay_workspace_id
        if test -n "$CMUX_WORKSPACE_ID"
            printf '%s\n' "$CMUX_WORKSPACE_ID"
            return 0
        end
        test -n "$CMUX_TAB_ID"; or return 1
        printf '%s\n' "$CMUX_TAB_ID"
    end

    function _cmux_relay_rpc_bg --argument-names method params
        _cmux_socket_uses_remote_relay; or return 1
        set -l relay_cli (_cmux_relay_cli_path)
        test -n "$relay_cli"; or return 1
        "$relay_cli" rpc "$method" "$params" >/dev/null 2>&1 &
    end

    function _cmux_relay_rpc --argument-names method params
        _cmux_socket_uses_remote_relay; or return 1
        set -l relay_cli (_cmux_relay_cli_path)
        test -n "$relay_cli"; or return 1
        set -l response ("$relay_cli" rpc "$method" "$params" 2>/dev/null); or return 1
        set response (string join '' -- $response)
        string match -q '*"ok":false*' -- "$response"; and return 1
        string match -q '*"ok": false*' -- "$response"; and return 1
        return 0
    end

    function _cmux_report_tty_via_relay
        _cmux_socket_uses_remote_relay; or return 1
        test -n "$_CMUX_TTY_NAME"; or return 1
        test -n "$CMUX_TERMINAL_LIFECYCLE_ID"; or return 1
        test -n "$CMUX_SSH_ATTEMPT_ID"; or return 1
        set -l workspace_id (_cmux_relay_workspace_id); or return 1
        set -l tty_name_json (_cmux_json_escape "$_CMUX_TTY_NAME")
        set -l params "{\"workspace_id\":\"$workspace_id\",\"tty_name\":\"$tty_name_json\",\"terminal_lifecycle_id\":\"$CMUX_TERMINAL_LIFECYCLE_ID\",\"attempt_id\":\"$CMUX_SSH_ATTEMPT_ID\""
        if test -n "$CMUX_PANEL_ID"
            set params "$params,\"surface_id\":\"$CMUX_PANEL_ID\""
        end
        set params "$params}"
        _cmux_relay_rpc surface.report_tty "$params"
    end

    function _cmux_report_pwd_via_relay --argument-names pwd
        _cmux_socket_uses_remote_relay; or return 1
        test -n "$pwd"; or return 1
        set -l workspace_id (_cmux_relay_workspace_id); or return 1
        set -l pwd_json (_cmux_json_escape "$pwd")
        set -l params "{\"workspace_id\":\"$workspace_id\",\"path\":\"$pwd_json\""
        if test -n "$CMUX_PANEL_ID"
            set params "$params,\"surface_id\":\"$CMUX_PANEL_ID\""
        end
        set params "$params}"
        _cmux_relay_rpc_bg surface.report_pwd "$params"
    end

    function _cmux_report_shell_activity_state_via_relay --argument-names state
        _cmux_socket_uses_remote_relay; or return 1
        test -n "$state"; or return 1
        set -l workspace_id (_cmux_relay_workspace_id); or return 1
        set -l params "{\"workspace_id\":\"$workspace_id\",\"state\":\"$state\""
        if test -n "$CMUX_PANEL_ID"
            set params "$params,\"surface_id\":\"$CMUX_PANEL_ID\""
        end
        if test -n "$CMUX_TERMINAL_LIFECYCLE_ID"
            set params "$params,\"terminal_lifecycle_id\":\"$CMUX_TERMINAL_LIFECYCLE_ID\""
        end
        set params "$params}"
        _cmux_relay_rpc_bg surface.report_shell_state "$params"
    end

    function _cmux_ports_kick_via_relay --argument-names reason
        _cmux_socket_uses_remote_relay; or return 1
        set -l workspace_id (_cmux_relay_workspace_id); or return 1
        test -n "$reason"; or set reason command
        set -l params "{\"workspace_id\":\"$workspace_id\",\"reason\":\"$reason\""
        if test -n "$CMUX_PANEL_ID"
            set params "$params,\"surface_id\":\"$CMUX_PANEL_ID\""
        end
        set params "$params}"
        _cmux_relay_rpc_bg surface.ports_kick "$params"
    end

    function _cmux_path_prepend_unique_directory --argument-names directory skipped_directory
        test -n "$directory"; or return 0
        set -l next_path "$directory"
        for entry in $PATH
            test "$entry" = "$directory"; and continue
            test -n "$skipped_directory"; and test "$entry" = "$skipped_directory"; and continue
            set -a next_path "$entry"
        end
        set -gx PATH $next_path
    end

    function _cmux_fix_path
        set -q CMUX_SHELL_INTEGRATION_DIR; and test -n "$CMUX_SHELL_INTEGRATION_DIR"; or return 0
        set -l integration_dir (string trim -r -c / -- "$CMUX_SHELL_INTEGRATION_DIR")
        string match -q '*/Resources/shell-integration' -- "$integration_dir"; or return 0
        set -l resources_dir (string replace -r '/shell-integration$' '' -- "$integration_dir")
        set -l gui_dir (string replace -r '/Resources$' '/MacOS' -- "$resources_dir")
        set -l bin_dir "$resources_dir/bin"
        test -d "$bin_dir"; or return 0
        _cmux_path_prepend_unique_directory "$bin_dir" "$gui_dir"
    end

    function _cmux_use_bsd_stat
        test -x /usr/bin/stat; or return 1
        if set -q OSTYPE; and test -n "$OSTYPE"
            string match -q 'darwin*' -- "$OSTYPE"
            return $status
        end
        test -d /System/Library/CoreServices
    end

    # Succeeds when every directory, checked in order, is an absolute path to
    # a real directory (not a symlink) owned by this user that no one else can
    # write to, with a safe ancestry. Sticky shared ancestors (such as /tmp)
    # are safe; a non-sticky writable ancestor can rename a checked child.
    function _cmux_private_dirs --argument-names create
        set -e argv[1]
        test (count $argv) -gt 0; or return 1
        set -l use_stat 0
        _cmux_use_bsd_stat; and set use_stat 1
        for dir in $argv
            string match -q '/*' -- "$dir"; or return 1
            # A directory mkdir just created is ours and already 0700.
            if test "$create" = 1; and not test -e "$dir"; and not test -L "$dir"
                /bin/mkdir -m 700 -- "$dir" >/dev/null 2>&1; or return 1
            end
            test -d "$dir"; and not test -L "$dir"; and test -O "$dir"; or return 1
            if test $use_stat -eq 1
                _cmux_private_path_chain_stat "$dir"; or return 1
                continue
            end
            # fish can't read mode bits; find's -type d uses lstat here.
            set -l private_dir (/usr/bin/find "$dir" -prune -type d ! -perm -020 ! -perm -002 -print 2>/dev/null)
            test "$private_dir" = "$dir"; or return 1
            _cmux_private_path_chain "$dir"; or return 1
        end
    end

    # The same checks as _cmux_private_path_chain plus the directory's own mode,
    # from one BSD stat for the whole chain, so a new shell's cost doesn't grow
    # with the folder's depth. BSD stat doesn't follow symlinks either.
    function _cmux_private_path_chain_stat --argument-names start
        string match -q '*'\n'*' -- "$start"; and return 1
        set -l canonical (_cmux_resolve_path "$start"); or return 1
        test (count $canonical) -eq 1; or return 1
        string match -q '*'\n'*' -- "$canonical"; and return 1

        set -l chains "$start"
        test "$canonical" = "$start"; or set -a chains "$canonical"
        set -l nodes
        for chain_start in $chains
            set -l current "$chain_start"
            while true
                if not contains -- "$current" $nodes
                    set -a nodes "$current"
                end
                test "$current" = /; and break
                set current (string replace -r '/[^/]*$' '' -- "$current")
                test -n "$current"; or set current /
            end
        end

        set -l stats (/usr/bin/stat -f '%u %Mp %Lp %HT' -- $nodes 2>/dev/null); or return 1
        test (count $stats) -eq (count $nodes); or return 1

        set -l uid_me "$EUID"
        if test -z "$uid_me"
            set uid_me (id -u)
        end

        set -l idx 0
        for line in $stats
            set idx (math $idx + 1)
            set -l node "$nodes[$idx]"
            set -l parts (string split -m 3 ' ' -- "$line")
            test (count $parts) -eq 4; or return 1
            set -l uid "$parts[1]"
            set -l special "$parts[2]"
            set -l lp "$parts[3]"
            set -l kind "$parts[4]"

            string match -qr '^[0-7]+$' -- "$special"; or return 1
            string match -qr '^[0-7]{1,3}$' -- "$lp"; or return 1
            if test "$uid" != "$uid_me"; and test "$uid" != 0
                return 1
            end

            switch "$kind"
                case Directory
                    test -x "$node"; or return 1
                    set -l writable 0
                    if string match -qr '[2367].$|.[2367]$' -- "000$lp"
                        set writable 1
                    end
                    # Only an ancestor may be shared through the sticky bit.
                    if test $idx -eq 1
                        test "$uid" = "$uid_me"; or return 1
                        test $writable -eq 0; or return 1
                    else if test $writable -eq 1
                        string match -qr '^[1357]$' -- "$special"; or return 1
                    end
                case 'Symbolic Link'
                    test $idx -gt 1; or return 1
                case '*'
                    return 1
            end
        end
        return 0
    end

    function _cmux_private_path_chain --argument-names start
        set -l paths "$start"
        set -l canonical (_cmux_resolve_path "$start"); or return 1
        test "$canonical" = "$start"; or set -a paths "$canonical"
        for chain_start in $paths
            set -l current "$chain_start"
            while true
                _cmux_private_path_node "$current"; or return 1
                test "$current" = /; and break
                set current (string replace -r '/[^/]*$' '' -- "$current")
                test -n "$current"; or set current /
            end
        end
    end

    function _cmux_resolve_path --argument-names path
        if builtin -q path
            path resolve -- "$path"
        else if test -x /usr/bin/realpath
            /usr/bin/realpath -- "$path"
        else if test -x /bin/realpath
            /bin/realpath -- "$path"
        else if test -x /usr/bin/readlink
            /usr/bin/readlink -f -- "$path"
        else
            return 1
        end
    end

    function _cmux_private_path_node --argument-names current
        set -l owner
        if test -d "$current"; and not test -L "$current"
            set owner (/usr/bin/find -P "$current" -prune \( -uid "$EUID" -o -uid 0 \) -print 2>/dev/null)
            test "$owner" = "$current"; or return 1
            test -x "$current"; or return 1
            set -l private (/usr/bin/find -P "$current" -prune -type d ! -perm -020 ! -perm -002 -print 2>/dev/null)
            test "$private" = "$current"; and return 0
            set -l sticky (/usr/bin/find -P "$current" -prune -type d -perm -1000 -print 2>/dev/null)
            test "$sticky" = "$current"; and return 0
            return 1
        end
        if test -L "$current"
            set owner (/usr/bin/find -P "$current" -prune \( -uid "$EUID" -o -uid 0 \) -print 2>/dev/null)
            test "$owner" = "$current"
            return $status
        end
        return 1
    end

    set -g _CMUX_CLAUDE_WRAPPER_SHIM_VERIFIED ""
    function _cmux_install_cli_command_shim --argument-names command_name wrapper_path
        set -l surface_component "$fish_pid"
        if set -q CMUX_SURFACE_ID; and test -n "$CMUX_SURFACE_ID"
            set surface_component "$CMUX_SURFACE_ID"
        end
        set -l shim_root ""
        if set -q CMUX_CLAUDE_WRAPPER_SHIM_ROOT
            set shim_root (string trim -r -c / -- "$CMUX_CLAUDE_WRAPPER_SHIM_ROOT")
        end
        set -l tmp_root /tmp
        if set -q TMPDIR; and test -n "$TMPDIR"
            set tmp_root (string trim -r -c / -- "$TMPDIR")
        end
        set -l legacy_shim_root "$tmp_root/cmux-cli-shims/$surface_component"
        set -l shim_state "$HOME/.cmuxterm"
        set -l rejected_root ""
        # An inherited root is reused only while it is still private.
        # Otherwise the shell makes its own, and skips the shim if it can't.
        if test -z "$shim_root"; or not string match -q "*/cmux-cli-shims/$surface_component" -- "$shim_root"; or test "$shim_root" = "$legacy_shim_root"; or not _cmux_private_dirs 0 (string replace -r '/[^/]*$' '' -- "$shim_root") "$shim_root"
            # Keep a shim root this shell did not accept off PATH.
            if string match -qr '/cmux-cli-shims/[^/]+$' -- "$shim_root"
                set rejected_root "$shim_root"
            end
            set shim_root "$shim_state/cmux-cli-shims/$surface_component"
            if not string match -q '/*' -- "$HOME"; or not _cmux_private_dirs 1 "$shim_state" "$shim_state/cmux-cli-shims" "$shim_root"
                if test "$command_name" = claude
                    set -e CMUX_CLAUDE_WRAPPER_SHIM
                    set -e CMUX_CLAUDE_WRAPPER_SHIM_ROOT
                    set -g _CMUX_CLAUDE_WRAPPER_SHIM_VERIFIED ""
                end
                if test -n "$rejected_root"
                    set -l next_path
                    for entry in $PATH
                        test "$entry" = "$rejected_root"; or set -a next_path "$entry"
                    end
                    set -gx PATH $next_path
                end
                return 0
            end
        end
        set -l shim_path "$shim_root/$command_name"
        begin
            printf '%s\n' '#!/usr/bin/env bash'
            if test "$command_name" = claude
                printf 'cmux_wrapper=%s\n' (string escape --style=script -- "$wrapper_path")
                printf '%s\n' 'if [[ ! -x "$cmux_wrapper" && -n "${CMUX_BUNDLED_CLI_PATH:-}" ]]; then'
                printf '%s\n' '    cmux_candidate="$(dirname "$CMUX_BUNDLED_CLI_PATH")/cmux-claude-wrapper"'
                printf '%s\n' '    if [[ -x "$cmux_candidate" ]]; then'
                printf '%s\n' '        cmux_wrapper="$cmux_candidate"'
                printf '%s\n' '    fi'
                printf '%s\n' 'fi'
                printf '%s\n' 'if [[ ! -x "$cmux_wrapper" ]]; then'
                printf '%s\n' '    cmux_cli="$(command -v cmux 2>/dev/null || true)"'
                printf '%s\n' '    if [[ -n "$cmux_cli" ]]; then'
                printf '%s\n' '        cmux_candidate="$(dirname "$cmux_cli")/cmux-claude-wrapper"'
                printf '%s\n' '        if [[ -x "$cmux_candidate" ]]; then'
                printf '%s\n' '            cmux_wrapper="$cmux_candidate"'
                printf '%s\n' '        fi'
                printf '%s\n' '    fi'
                printf '%s\n' 'fi'
                printf 'export CMUX_CLAUDE_WRAPPER_SHIM=%s\n' (string escape --style=script -- "$shim_path")
                printf 'export CMUX_CLAUDE_WRAPPER_SHIM_ROOT=%s\n' (string escape --style=script -- "$shim_root")
                printf '%s\n' 'if [[ -x "$cmux_wrapper" ]]; then'
                printf '%s\n' '    exec "$cmux_wrapper" "$@"'
                printf '%s\n' 'fi'
                printf '%s\n' 'cmux_path_without_shim=""'
                printf '%s\n' 'cmux_old_ifs="$IFS"'
                printf '%s\n' 'IFS=:'
                printf '%s\n' 'for cmux_entry in ${PATH:-}; do'
                printf '%s\n' '    if [[ "$cmux_entry" == "$CMUX_CLAUDE_WRAPPER_SHIM_ROOT" || "$cmux_entry" == */cmux-cli-shims/* || "$cmux_entry" == */cmux-cli-shims ]]; then'
                printf '%s\n' '        continue'
                printf '%s\n' '    fi'
                printf '%s\n' '    if [[ -z "$cmux_path_without_shim" ]]; then'
                printf '%s\n' '        cmux_path_without_shim="$cmux_entry"'
                printf '%s\n' '    else'
                printf '%s\n' '        cmux_path_without_shim="$cmux_path_without_shim:$cmux_entry"'
                printf '%s\n' '    fi'
                printf '%s\n' 'done'
                printf '%s\n' 'IFS="$cmux_old_ifs"'
                printf '%s\n' 'export PATH="$cmux_path_without_shim"'
                printf '%s\n' 'exec claude "$@"'
            else
                printf 'exec %s "$@"\n' (string escape --style=script -- "$wrapper_path")
            end
        end >"$shim_path" 2>/dev/null; or return 0
        chmod 0700 "$shim_path" >/dev/null 2>&1; or return 0
        if test "$command_name" = claude
            set -gx CMUX_CLAUDE_WRAPPER_SHIM "$shim_path"
            set -gx CMUX_CLAUDE_WRAPPER_SHIM_ROOT "$shim_root"
            set -g _CMUX_CLAUDE_WRAPPER_SHIM_VERIFIED "$shim_path"
        end
        _cmux_path_prepend_unique_directory "$shim_root" "$rejected_root"
    end

    function _cmux_install_cli_wrapper --argument-names command_name wrapper_file
        if test "$command_name" = claude; and set -q CMUX_CLAUDE_INTEGRATION_DISABLED; and test "$CMUX_CLAUDE_INTEGRATION_DISABLED" = 1
            return 0
        end
        test -n "$CMUX_SHELL_INTEGRATION_DIR"; or return 0
        set -l integration_dir (string replace -r '/$' '' -- "$CMUX_SHELL_INTEGRATION_DIR")
        set -l bundle_dir (string replace -r '/shell-integration$' '' -- "$integration_dir")
        set -l wrapper_path "$bundle_dir/bin/$wrapper_file"
        test -x "$wrapper_path"; or return 0

        if test "$command_name" = claude
            _cmux_install_cli_command_shim "$command_name" "$wrapper_path"
        end
        functions -q "$command_name"; and return 0
        switch "$command_name"
            case claude
                function claude --wraps "$wrapper_path" --inherit-variable wrapper_path
                    # Only run a shim this shell wrote into a directory it checked.
                    if test -n "$_CMUX_CLAUDE_WRAPPER_SHIM_VERIFIED"; and test "$CMUX_CLAUDE_WRAPPER_SHIM" = "$_CMUX_CLAUDE_WRAPPER_SHIM_VERIFIED"; and test -x "$_CMUX_CLAUDE_WRAPPER_SHIM_VERIFIED"
                        "$CMUX_CLAUDE_WRAPPER_SHIM" $argv
                    else if test -x "$wrapper_path"
                        "$wrapper_path" $argv
                    else
                        command claude $argv
                    end
                end
            case grok
                function grok --wraps "$wrapper_path" --inherit-variable wrapper_path
                    "$wrapper_path" $argv
                end
            case agy
                function agy --wraps "$wrapper_path" --inherit-variable wrapper_path
                    "$wrapper_path" $argv
                end
            case muse
                function muse --wraps "$wrapper_path" --inherit-variable wrapper_path
                    "$wrapper_path" $argv
                end
        end
    end

    _cmux_install_cli_wrapper claude cmux-claude-wrapper
    _cmux_install_cli_wrapper agy agy
    _cmux_install_cli_wrapper grok grok
    _cmux_install_cli_wrapper muse muse

    function _cmux_report_tty_once
        test "$_CMUX_TTY_REPORTED" = 1; and return 0
        if test -z "$_CMUX_TTY_NAME"
            set -g _CMUX_TTY_NAME (tty 2>/dev/null | string replace -r '^.*/' '')
        end
        test -n "$_CMUX_TTY_NAME"; or return 0
        test "$_CMUX_TTY_NAME" != "not a tty"; or return 0

        if _cmux_socket_is_unix
            test -n "$CMUX_TAB_ID"; or return 0
            test -n "$CMUX_PANEL_ID"; or return 0
            set -g _CMUX_TTY_REPORTED 1
            _cmux_send_bg "report_tty $_CMUX_TTY_NAME --tab=$CMUX_TAB_ID --panel=$CMUX_PANEL_ID"
        else if _cmux_socket_uses_remote_relay
            # Treat the first relay report as a readiness barrier. Latch only
            # after acknowledgement so later prompts retry transient failures.
            _cmux_report_tty_via_relay; or return 0
            set -g _CMUX_TTY_REPORTED 1
        end
    end

    function _cmux_report_shell_activity_state --argument-names state
        test -n "$state"; or return 0
        test -n "$CMUX_TAB_ID"; or return 0
        if _cmux_socket_is_unix
            test -n "$CMUX_PANEL_ID"; or return 0
        end
        test "$_CMUX_SHELL_ACTIVITY_LAST" = "$state"; and return 0
        set -g _CMUX_SHELL_ACTIVITY_LAST "$state"
        if _cmux_socket_is_unix
            set -l payload "report_shell_state $state --tab=$CMUX_TAB_ID --panel=$CMUX_PANEL_ID"
            if test -n "$CMUX_TERMINAL_LIFECYCLE_ID"
                set payload "$payload --terminal-lifecycle-id=$CMUX_TERMINAL_LIFECYCLE_ID"
            end
            _cmux_send_bg "$payload"
        else
            _cmux_report_shell_activity_state_via_relay "$state"; or set -g _CMUX_SHELL_ACTIVITY_LAST ""
        end
    end

    function _cmux_reset_terminal_keyboard_protocols
        isatty stdout; or test -n "$CMUX_TEST_FORCE_KEYBOARD_RESET$CMUX_TEST_FORCE_KITTY_RESET"; or return 0
        printf '\033[>m\033[<8u'
    end

    # A TUI killed mid-run leaves its modes on: mouse reporting types reports
    # like 35;1;13M at the prompt. After the command and before fish's reader
    # turns bracketed paste back on. ESC 7 keeps the primary screen's cursor
    # where it is when leaving an alternate screen that is not up; tmux and
    # screen keep the 1049 cursor apart from ESC 7, so they skip that part.
    function _cmux_reset_terminal_leftover_modes --on-event fish_postexec
        isatty stdout; or test -n "$CMUX_TEST_FORCE_KEYBOARD_RESET"; or return 0
        printf '\033[?9l\033[?1000l\033[?1002l\033[?1003l\033[?1005l\033[?1006l\033[?1015l\033[?1016l\033[?1004l\033[?2004l\033[?25h'
        test -n "$TMUX$STY"; or printf '\033\067\033[?1049l'
    end

    function _cmux_ports_kick --argument-names reason now
        test -n "$reason"; or set reason command
        test -n "$CMUX_TAB_ID"; or return 0
        if test -n "$now"
            set -g _CMUX_PORTS_LAST_RUN "$now"
        else
            set -g _CMUX_PORTS_LAST_RUN (_cmux_now)
        end
        if _cmux_socket_is_unix
            test -n "$CMUX_PANEL_ID"; or return 0
            _cmux_send_bg "ports_kick --tab=$CMUX_TAB_ID --panel=$CMUX_PANEL_ID --reason=$reason"
        else
            _cmux_ports_kick_via_relay "$reason"
        end
    end

    function _cmux_preexec --on-event fish_preexec
        # Claude reports its own cwd through hooks while it runs (`claude
        # --worktree` moves it to another checkout), so the next prompt must
        # re-report $PWD even though the shell never left it.
        if string match -qr -- '(^|[\s;&|(/])(claude|cmux-claude-wrapper)($|[\s;&|)])' $argv[1]
            set -g _CMUX_PWD_LAST_PWD ""
        end
        _cmux_tmux_sync_cmux_environment
        _cmux_report_tty_once
        _cmux_report_shell_activity_state running
        _cmux_ports_kick command
    end

    function _cmux_prompt --on-event fish_prompt
        _cmux_tmux_sync_cmux_environment
        _cmux_reset_terminal_keyboard_protocols
        _cmux_report_tty_once
        _cmux_report_shell_activity_state prompt
        set -l pwd "$PWD"
        if test "$pwd" != "$_CMUX_PWD_LAST_PWD"
            if _cmux_socket_is_unix
                if test -n "$CMUX_TAB_ID"; and test -n "$CMUX_PANEL_ID"
                    set -l qpwd (_cmux_json_escape "$pwd")
                    if _cmux_send_bg "report_pwd \"$qpwd\" --tab=$CMUX_TAB_ID --panel=$CMUX_PANEL_ID"
                        set -g _CMUX_PWD_LAST_PWD "$pwd"
                    end
                end
            else if _cmux_report_pwd_via_relay "$pwd"
                set -g _CMUX_PWD_LAST_PWD "$pwd"
            end
        end
        set -l now (_cmux_now)
        if test (math "$now - $_CMUX_PORTS_LAST_RUN") -ge 5
            _cmux_ports_kick refresh "$now"
        end
    end
end

set -l _cmux_user_config_home ""
if set -q CMUX_FISH_CONFIG_HOME
    set _cmux_user_config_home "$CMUX_FISH_CONFIG_HOME"
else if set -q HOME
    set _cmux_user_config_home "$HOME/.config"
end

set -l _cmux_user_config "$_cmux_user_config_home/fish/config.fish"
if not set -q CMUX_FISH_USER_CONFIG_ALREADY_LOADED; and test -n "$_cmux_user_config_home"; and test "$_cmux_user_config_home" != "$XDG_CONFIG_HOME"
    set -gx XDG_CONFIG_HOME "$_cmux_user_config_home"

    set -l _cmux_user_functions "$_cmux_user_config_home/fish/functions"
    if test -d "$_cmux_user_functions"; and not contains -- "$_cmux_user_functions" $fish_function_path
        set -g fish_function_path "$_cmux_user_functions" $fish_function_path
    end

    set -l _cmux_user_completions "$_cmux_user_config_home/fish/completions"
    if test -d "$_cmux_user_completions"; and not contains -- "$_cmux_user_completions" $fish_complete_path
        set -g fish_complete_path "$_cmux_user_completions" $fish_complete_path
    end

    for _cmux_user_conf in "$_cmux_user_config_home"/fish/conf.d/*.fish
        if test -r "$_cmux_user_conf"
            source "$_cmux_user_conf"
        end
    end

    if test -r "$_cmux_user_config"
        source "$_cmux_user_config"
    end
end

# Run after the user's config so cmux's bundled commands keep precedence even
# when shell startup replaced PATH. Remote integrations do not use the bundled
# `shell-integration` layout, so the helper leaves their PATH unchanged.
functions -q _cmux_fix_path; and _cmux_fix_path
functions -e _cmux_fix_path
