import { intl } from "../../ui/intl";

/// The argv as the person reads it: `sudo` and each argument, quoted when it holds a space or a
/// shell character, so what runs is exactly what the card shows (sudo gets the argv, no shell).
export function commandLine(argv: readonly string[]): string {
  return commandWords(argv).join(" ");
}

/// The command line's words, one per argument as `commandLine` quotes it (a quoted argument with spaces
/// stays one word), for the card to wrap only between arguments: joined with one space they are
/// `commandLine(argv)`, so a selection or copy of the block reads exactly what sudo runs.
export function commandWords(argv: readonly string[]): string[] {
  const quote = (arg: string) =>
    arg !== "" && /^[\w@%+=:,./-]+$/.test(arg) ? arg : `'${arg.replaceAll("'", `'\\''`)}'`;
  return ["sudo", ...argv.map(quote)];
}

/// A time limit in its largest whole unit, in the pane's language: 600 is "10 min", 20 "20 sec",
/// 3600 "1 hr" (Intl's short unit), never "600 s".
export function limitText(seconds: number, language: string): string {
  const [value, unit] =
    seconds % 3600 === 0
      ? [seconds / 3600, "hour"]
      : seconds % 60 === 0
        ? [seconds / 60, "minute"]
        : [seconds, "second"];
  return intl.NumberFormat(language, { style: "unit", unit, unitDisplay: "short" }).format(value);
}
