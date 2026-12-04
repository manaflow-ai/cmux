/**
 * The guest shell that writes a stand-in harness profile on a Cloud machine: acpmux's `cli-agent` over a script in
 * the guest's HOME. One writer for every journey that installs a stand-in (auto-journey.ts, autocloud-sync-probe.ts).
 *
 * Why one: both copies spliced `'"$HOME"'` into a double-quoted printf word, where single quotes stay literal, so the
 * profile said `args = [..., "'/home/cmux'/.cmux/auto-journey-agent.sh"]`. Every VM turn then failed with "starting
 * '/home/cmux'/.cmux/auto-journey-agent.sh: No such file or directory (os error 2)" (run 47037378179, 2026-12-03),
 * and the Auto mode journey had no green run since 2026-11-25.
 *
 * Expects the guest prelude's `$c` (the guest's cmux-tui) to be set.
 */

/** A script path under the guest's HOME, as the shell spells it inside double quotes: `$HOME/<rel>`. */
export const guestScript = (rel: string): string => `$HOME/${rel.replace(/^\/+/, "")}`;

/** Shell that writes `$HOME/.config/cmux/harnesses/<harness>.toml`. Every word that holds `$HOME` or `$c` is
 * double-quoted, so the shell expands it and nothing else is spliced; names that would need quoting are refused. */
export const writeGuestHarnessProfile = (harness: string, scriptRel: string): string => {
  if (!/^[A-Za-z0-9_.-]+$/.test(harness)) throw new Error(`harness id ${JSON.stringify(harness)} is not a plain name`);
  if (!/^[A-Za-z0-9_./-]+$/.test(scriptRel)) throw new Error(`script path ${JSON.stringify(scriptRel)} is not a plain path`);
  const script = guestScript(scriptRel);
  return (
    `mkdir -p "$HOME/.config/cmux/harnesses"; printf '%s\\n' 'schema = 1' 'id = "${harness}"' 'protocol = "acp"' ` +
    `"command = \\"$c\\"" "args = [\\"acp\\", \\"cli-agent\\", \\"--\\", \\"${script}\\"]" > "$HOME/.config/cmux/harnesses/${harness}.toml"; `
  );
};
