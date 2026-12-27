public import CmuxNextProcessEnvironment

/// The terminal receiver script (`cmux cloud deliver-secrets` over ssh). Kept in `CmuxNextCloud` while the
/// transport-neutral delivery protocol lives in `CmuxNextProcessEnvironment` (`CloudMachineSecrets+Delivery.swift`).
extension CloudMachineSecrets {
    /// The receiver (`~/.cmux/machine-config/receive-secrets`, run with `sh`). It replaces the whole
    /// file, so a removed or renamed secret goes too; the payload stays in a 0700 temporary folder
    /// that is removed on every exit. It needs nothing but sh, stty, base64, mktemp and sha256sum or shasum.
    public static let receiver = #"""
        #!/bin/sh
        # cmux secret receiver, written by the cmux app (cmux cloud deliver-secrets). Values arrive
        # typed over the app's daemon link with echo off; they never reach the screen, argv or a log.
        set -u
        umask 077
        # The ticket (the app's nonce, its payload key and the names it sends, never a value) is read and
        # removed first: no environment, argv, screen or terminal receipt holds them.
        ticket=${1:-} nonce= mackey= names=
        if [ -n "$ticket" ] && [ -f "$ticket" ] && [ ! -L "$ticket" ]; then
          { IFS= read -r nonce && IFS= read -r mackey && IFS= read -r names; } < "$ticket" || nonce=
        fi
        [ -n "$ticket" ] && rm -f "$ticket"
        out="$HOME/.config/cmux/machine-secrets.env"
        mkdir -p "${out%/*}" && chmod 700 "${out%/*}" || { echo "CMUX-SECRETS-ERR mkdir"; exit 1; }
        # Beside the file, so the final rename is atomic and nothing lands in a shared /tmp.
        tmp=$(mktemp -d "${out%/*}/.secrets.XXXXXX") || { echo "CMUX-SECRETS-ERR mktemp"; exit 1; }
        # A sender that never finishes (the Mac went away) does not keep this receiver or its terminal.
        # It holds no terminal, and its sleep ends with it.
        ( sleep 120 & s=$!; trap 'kill "$s" 2>/dev/null; exit 0' TERM; wait "$s" && kill -TERM $$ 2>/dev/null ) </dev/null >/dev/null 2>&1 &
        watchdog=$!
        # Echo stays off on every exit: the terminal is closed after, and a payload typed into it after
        # an early exit (another client sent EOF) never shows.
        cleanup() { kill "$watchdog" 2>/dev/null; rm -rf "$tmp"; }
        trap cleanup EXIT
        trap 'echo "CMUX-SECRETS-ERR interrupted"; exit 1' INT HUP TERM
        stty -echo 2>/dev/null || { echo "CMUX-SECRETS-ERR no-tty"; exit 1; }
        # SHA-256 and base64 decoding as Linux (coreutils) or macOS (shasum, base64 -D) spell them.
        digest() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
        unbase64() { if printf 'eA==' | base64 -d >/dev/null 2>&1; then base64 -d; else base64 -D; fi; }
        case "$nonce" in ''|*[!0-9A-Fa-f]*) echo "CMUX-SECRETS-ERR nonce"; exit 1 ;; esac
        case "$mackey" in ''|*[!0-9A-Fa-f]*) echo "CMUX-SECRETS-ERR nonce"; exit 1 ;; esac
        echo "CMUX-SECRETS-READY $nonce"
        : > "$tmp/b64"
        mac=""
        while IFS= read -r line; do
          [ "$line" = "CMUX-SECRETS-END $mackey" ] && break
          case "$line" in "CMUX-SECRETS-MAC "*) mac=${line#CMUX-SECRETS-MAC }; continue ;; esac
          printf '%s\n' "$line" >> "$tmp/b64" || { echo "CMUX-SECRETS-ERR write"; exit 1; }
        done
        [ "${line:-}" = "CMUX-SECRETS-END $mackey" ] || { echo "CMUX-SECRETS-ERR eof"; exit 1; }
        # Only what the app typed: the key never reached a screen, so nobody else could make this match.
        want=$({ printf '%s\n' "$mackey"; cat "$tmp/b64"; } | digest | cut -d' ' -f1)
        [ -n "$mac" ] && [ "$mac" = "$want" ] || { echo "CMUX-SECRETS-ERR bad-mac"; exit 1; }
        unbase64 < "$tmp/b64" > "$tmp/pairs" 2>/dev/null || { echo "CMUX-SECRETS-ERR bad-base64"; exit 1; }
        n=0
        : > "$tmp/env"
        while IFS= read -r pair || [ -n "$pair" ]; do
          key=${pair%%=*}
          value=${pair#*=}
          case "$key" in ''|[0-9]*|*[!A-Za-z0-9_]*) echo "CMUX-SECRETS-ERR bad-name"; exit 1 ;; esac
          [ "$key" = "$pair" ] && { echo "CMUX-SECRETS-ERR bad-line"; exit 1; }
          case " $names " in *" $key "*) ;; *) echo "CMUX-SECRETS-ERR bad-name"; exit 1 ;; esac
          grep -q "^export $key=" "$tmp/env" && { echo "CMUX-SECRETS-ERR duplicate"; exit 1; }
          quoted=$(printf '%s' "$value" | sed "s/'/'\\\\''/g") || { echo "CMUX-SECRETS-ERR write"; exit 1; }
          printf "export %s='%s'\n" "$key" "$quoted" >> "$tmp/env" || { echo "CMUX-SECRETS-ERR write"; exit 1; }
          n=$((n + 1))
        done < "$tmp/pairs"
        # Complete or nothing: the file that replaces the old set must hold every line it was sent.
        [ "$(grep -c '^export ' "$tmp/env")" -eq "$n" ] || { echo "CMUX-SECRETS-ERR write"; exit 1; }
        chmod 600 "$tmp/env" || { echo "CMUX-SECRETS-ERR write"; exit 1; }
        sync "$tmp/env" 2>/dev/null || true
        mv -f "$tmp/env" "$out" || { echo "CMUX-SECRETS-ERR write"; exit 1; }
        # Proof that this receiver, which holds the key, wrote the set: an OK typed by anyone else lacks it.
        tok=$(printf '%s\nok %s' "$mackey" "$n" | digest | cut -c1-32)
        echo "CMUX-SECRETS-OK $n $tok"
        """#
}
