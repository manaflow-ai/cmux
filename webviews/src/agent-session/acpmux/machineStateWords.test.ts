// Replays Rust's machine state words (cmux-cloud-machine `power::Word`, in
// schemas/cloud-machine-power/table.json) against the composer's machine chip and the machine card:
// one word per state on both. The chip said "Paused" where its card said "Asleep" (2026-12-01); a word
// that drifts from the table, on either, fails here.
import { expect, test } from "bun:test";
import table from "../../../../schemas/cloud-machine-power/table.json";
import { type StringKey, translate } from "./i18n";
import { machineChipStateWith, STATE_WORDS } from "./machine/machineChipModel";
import { machineCardStatus } from "./machineCardModel";
import { machineStatusWord } from "./machineCardText";
import { MACHINE_WORD_KEYS } from "./machineStateWords";

const t = (key: StringKey) => translate(key, {}, "en");
const words = table.words as { id: string; english: string }[];
const english = (id: string) => words.find((word) => word.id === id)?.english;

test("every word the chip and the card draw is the table's, in the table's English", () => {
  for (const [id, key] of Object.entries(MACHINE_WORD_KEYS)) {
    expect(english(id)).toBeDefined();
    expect(t(key)).toBe(english(id) as string);
  }
  // A machine on its way out draws no word on either: the one table word with no key here.
  expect(words.map((word) => word.id).filter((id) => !(id in MACHINE_WORD_KEYS))).toEqual(["deleting"]);
});

test("the chip and the card say the same word of the same machine", () => {
  // `CloudMachineStage` names (cloudMachines.ts) and the record status each one shows.
  const stages: Record<string, string> = {
    ready: "running",
    paused: "paused",
    requesting: "provisioning",
    creating: "provisioning",
    booting: "starting",
    connecting: "starting",
    resuming: "starting",
    failed: "failed",
  };
  const statusWords = table.statusWords as Record<string, string | null>;
  for (const [stage, status] of Object.entries(stages)) {
    const want = english(statusWords[status] as string) as string;
    const cardStatus = machineCardStatus({ stage }, true);
    expect(cardStatus).toBeDefined();
    expect(machineStatusWord(cardStatus as NonNullable<typeof cardStatus>, t)).toBe(want);
    // The chip draws no word for a ready machine (its name says it); every other state's is the card's.
    const key = STATE_WORDS[machineChipStateWith("ready", stage)];
    if (stage === "ready") expect(key).toBeUndefined();
    else expect(key && t(key)).toBe(want);
  }
  // On its way down the chip already reads Asleep, the table's word for `pausing`.
  const pausing = STATE_WORDS[machineChipStateWith("ready", "pausing")];
  expect(pausing && t(pausing)).toBe(english(statusWords.pausing as string) as string);
});
