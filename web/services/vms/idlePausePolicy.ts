/**
 * The switch for classic Cloud's real-idle pause (Leo, 2026-12-02: machines
 * must not be left running). One environment variable,
 * `CMUX_VM_IDLE_PAUSE_V2`, turns on every part together:
 *
 * - the idle cron's default timeout drops to {@link VM_IDLE_PAUSE_V2_DEFAULT_MINUTES}
 *   minutes for machines that never chose one (a person's own choice stays);
 * - a terminal whose foreground command has written nothing to its terminal and
 *   read nothing from it for the whole timeout is quiet, not busy: an agent CLI
 *   sitting at its own prompt for days no longer keeps the machine up, while a
 *   mid-turn agent redraws its spinner and timer every second and stays busy;
 * - the status reconciler reads the provider's whole VM list once a run, so a
 *   paused row whose machine was woken by inbound traffic is found and paused
 *   again however many rows there are, and every running machine gets the
 *   provider's idle timer as a backstop ({@link PROVIDER_IDLE_BACKSTOP_SECONDS},
 *   kept off for a machine set to Off);
 * - new machines are created with that backstop and `automaticRestart: false`.
 *
 * On in staging, off in production until a staging soak (cmux-platform has the
 * same switch for the policy it serves). Set it on the Vercel project:
 * `CMUX_VM_IDLE_PAUSE_V2=1`.
 */
export const VM_IDLE_PAUSE_V2_ENV = "CMUX_VM_IDLE_PAUSE_V2";

export function vmIdlePauseV2Enabled(env: Readonly<Record<string, string | undefined>> = process.env): boolean {
  const value = env[VM_IDLE_PAUSE_V2_ENV]?.trim().toLowerCase();
  return value === "1" || value === "true" || value === "on";
}

/**
 * Minutes of real idleness before a machine without its own setting pauses,
 * with the switch on. The cron runs every 5 minutes, so a machine pauses on
 * the second idle probe in a row: 5 to 10 minutes after it went idle.
 */
export const VM_IDLE_PAUSE_V2_DEFAULT_MINUTES = 5;

/**
 * The provider's own idle timer, as a backstop under the cron. The provider counts
 * network and exec traffic: a mid-turn agent streams from its model API, and
 * the cron's own probe is an exec every 5 minutes, so this fires only on a
 * machine nothing has looked at or talked to for half an hour (a row the cron
 * cannot see, a machine left running by a lost write).
 */
export const PROVIDER_IDLE_BACKSTOP_SECONDS = 30 * 60;

/** The provider idle timer value that turns it off (FREESTYLE_PERSISTENT_IDLE_TIMEOUT_SECONDS). */
export const PROVIDER_IDLE_TIMER_OFF = -1;
