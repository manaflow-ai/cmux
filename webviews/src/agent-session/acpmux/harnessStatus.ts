// One harness's status as every model picker shows it (Leo 2026-12-12: "eliminate the sometimes a
// harness showing as unavailable bug"). The column picker and the full picker's rail both read it
// here, so a harness acpmux is retrying (`checking`) reads Checking… in each, never Unavailable.

export type HarnessStatus = "notInstalled" | "signIn" | "unavailable" | "checking";

/** What a picker knows of one harness on this machine. */
export type HarnessStatusFacts = {
  /** acpmux is retrying a failed model probe (`probeChecking`). */
  checking?: true;
  /** A catalog harness this machine does not have. */
  missing: boolean;
  /** Why it needs a sign-in first, if it does. */
  signInNote?: string;
  /** A failed probe left it unavailable here (`staleHere`). */
  unavailable: boolean;
  /** A named launch setup: it can still start from its tab, so it is never marked unavailable. */
  launchSetup: boolean;
};

/** The one status a picker shows for a harness, by precedence; undefined: none. */
export function harnessStatus(facts: HarnessStatusFacts): HarnessStatus | undefined {
  if (facts.missing) return "notInstalled";
  if (facts.signInNote) return "signIn";
  if (facts.unavailable) return facts.launchSetup ? undefined : "unavailable";
  return facts.checking ? "checking" : undefined;
}

export type HarnessStatusTexts = { notInstalled: string; unavailable: string; checking: string };

/** The column picker's tab note: a sign-in shows as its lock and log-in action, not a note. */
export function columnStatusNote(status: HarnessStatus | undefined, texts: HarnessStatusTexts): string | undefined {
  if (status === "notInstalled") return texts.notInstalled;
  if (status === "unavailable") return texts.unavailable;
  if (status === "checking") return texts.checking;
  return undefined;
}

/** The full picker's rail tab title part: its stale rows hide instead of an Unavailable word. */
export function railStatusNote(
  status: HarnessStatus | undefined,
  signInNote: string | undefined,
  texts: HarnessStatusTexts,
): string | undefined {
  if (status === "notInstalled") return texts.notInstalled;
  if (status === "signIn") return signInNote;
  if (status === "checking") return texts.checking;
  return undefined;
}
