// A Cloud machine's state word by its id in Rust's vocabulary (cmux-cloud-machine `power::Word`, carried
// by `schemas/cloud-machine-power/table.json`): the one place the composer's machine chip and the
// machine card take it from, so the chip cannot say "Paused" over a card that reads "Asleep" again
// (machineStateWords.test.ts replays the table). No `deleting`: neither draws a word for a machine on
// its way out.
import type { StringKey } from "./i18n";

export const MACHINE_WORD_KEYS = {
  awake: "machineCard.awake",
  asleep: "machineCard.asleep",
  waking: "machineCard.waking",
  failed: "machineCard.failed",
} as const satisfies Record<string, StringKey>;
