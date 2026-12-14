/**
 * Guest shell layout helpers for running commands as the unprivileged `cmux` work user on Cloud
 * machines (used by Automations and Cloud Chief).
 *
 * Fails closed: when the work user is not usable the command exits ACPMUX_EXIT_NO_WORK_USER with a
 * clear line on stderr, never falling back to root.
 */

/** Exit status of a command on a machine whose unprivileged work user is not usable: agents never run as root. */
export const ACPMUX_EXIT_NO_WORK_USER = 83

export const shellQuote = (value: string): string => `'${value.replace(/'/g, `'\\''`)}'`

const WORK_USER = "cmux"
const WORK_HOME = `/home/${WORK_USER}`
const DAEMON_TERMINAL_ENV = 'TERM=xterm-256color TERM_PROGRAM=cmux'
const NO_WORK_USER_LINE =
  `cmux: this machine's ${WORK_USER} user is not usable (missing, no setpriv, home not writable or no passwordless sudo), ` +
  `and agents never run as root. Recreate the machine from a current image to repair it.`

/**
 * CMUX_TUI_USER, _HOME, _BIN and _LAYOUT of the unprivileged work user.
 * Fails closed: when the work user is not usable the command exits ACPMUX_EXIT_NO_WORK_USER with a
 * clear line on stderr, never falling back to root.
 */
export const layoutSelector = (): string =>
  `if id -u ${WORK_USER} >/dev/null 2>&1 && command -v setpriv >/dev/null 2>&1 && ` +
  `setpriv --reuid=${WORK_USER} --regid=${WORK_USER} --init-groups test -w ${WORK_HOME} 2>/dev/null && ` +
  `setpriv --reuid=${WORK_USER} --regid=${WORK_USER} --init-groups sudo -n true >/dev/null 2>&1; then ` +
  `CMUX_TUI_USER=${WORK_USER}; CMUX_TUI_HOME=${WORK_HOME}; CMUX_TUI_LAYOUT=user; ` +
  `else echo ${shellQuote(NO_WORK_USER_LINE)} >&2; exit ${ACPMUX_EXIT_NO_WORK_USER}; fi; ` +
  `CMUX_TUI_BIN="$CMUX_TUI_HOME/.cmux/bin/cmux-tui"`

/** `command` as the daemon's user through setpriv. */
export const asDaemonUser = (command: string, options?: { readonly exec?: boolean }): string => {
  const run = options?.exec === true ? "exec " : ""
  return (
    `if [ "$CMUX_TUI_USER" = root ]; then ${run}env HOME="$CMUX_TUI_HOME" ${DAEMON_TERMINAL_ENV} ${command}; ` +
    `else ${run}setpriv --reuid="$CMUX_TUI_USER" --regid="$CMUX_TUI_USER" --init-groups ` +
    `env HOME="$CMUX_TUI_HOME" USER="$CMUX_TUI_USER" LOGNAME="$CMUX_TUI_USER" SHELL=/bin/bash ${DAEMON_TERMINAL_ENV} ${command}; fi`
  )
}
