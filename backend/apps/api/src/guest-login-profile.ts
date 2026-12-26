import { shellQuote } from "./cloud-acpmux-guest.ts"

/**
 * Runs a person's command on their machine with their login profile, and reports the command's own
 * exit code.
 *
 * `bash -lc COMMAND` does not: a login shell reads `~/.bash_logout` when COMMAND calls `exit`, and
 * that file can replace the code. Ubuntu's own one ends in `clear_console`, which fails without a
 * terminal, so under `set -e` every `exit N`, `exit 0` too, came back as 1. Only a login shell reads
 * that file, so this is an ordinary shell that reads the profile files itself, in a login shell's
 * order, and then runs COMMAND in the same shell: `$$`, traps, functions and stdin are as before.
 *
 * What still differs from a login shell: `shopt -q login_shell` says no, `logout` fails, and bash's
 * own messages count one line more (COMMAND starts on line 2, so that a profile's aliases and shell
 * options are in force when it is parsed). `--norc`: bash reads `~/.bashrc` for a command it takes to
 * come over SSH, which a login shell does not.
 */
export const LOGIN_PROFILE =
  `__cmux_env="\${BASH_ENV-}"; ` +
  `if [ -e /etc/profile ]; then . /etc/profile; fi; ` +
  `if [ -e ~/.bash_profile ]; then . ~/.bash_profile; elif [ -e ~/.bash_login ]; then . ~/.bash_login; elif [ -e ~/.profile ]; then . ~/.profile; fi; ` +
  // A login shell reads BASH_ENV after the profile, so also one the profile sets. One it was started with is already read.
  `if [ "\${BASH_ENV-}" != "$__cmux_env" ] && [ -e "\${BASH_ENV-}" ]; then . "$BASH_ENV"; fi; unset __cmux_env`

/** The words that run `command` in bash with the person's login profile. */
export const withLoginProfile = (command: string): string => `bash --norc -c ${shellQuote(`${LOGIN_PROFILE}\n${command}`)}`
