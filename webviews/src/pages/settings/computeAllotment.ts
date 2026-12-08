// Settings > Team > Compute's view-model: everything the card draws, derived from the backend's
// `AllotmentView` (cloud.allotment.get) with no React. The proposal sentence, the figure under each
// position of the dial, the member rows (sorted, with their notes), the meter's segments and ticks
// and the inbox's reason cards all come from here, so the three layouts are dumb renderers and the
// backend can later serve this shape itself. Money is micros (millionths of a US dollar); it is
// worded with the Cloud page's spend-cap formatter (pages/cloud/spendCap.ts).
import { day, usd } from "../cloud/spendCap";
import { intl } from "../../ui/intl";
import { t } from "./strings";
import type { AllotmentPosition, AllotmentReason, AllotmentView, ChiefTier, MemberUse, PersonHoldSeconds } from "./ops";

/** The Labs switch that mounts the card in Settings > Cloud (schemas/settings/source/labs.json);
 * off, the card draws nothing and reads nothing. */
export const TEAM_COMPUTE_LAB = "labs.teamCompute";

/** Pooled usage every seat includes each month. */
export const SEAT_MICROS = 25_000_000;
/** One step of extra commit, and what it costs a month (20% off). */
export const COMMIT_STEP_MICROS = 25_000_000;
export const STEP_PRICE_MICROS = 20_000_000;
const DAYS = 14;

export const POSITIONS: readonly AllotmentPosition[] = ["down", "hold", "up"];

/** The holds a team can choose for its people's machines; null is none. */
export const HOLD_CHOICES: readonly (PersonHoldSeconds | null)[] = [null, 300, 900, 1800];
/** What the one-switch control turns on. */
export const HOLD_SWITCH_SECONDS: PersonHoldSeconds = 1800;

export type HoldOption = { seconds: PersonHoldSeconds | null; label: string; selected: boolean };

/** The team's hold as the card draws it: the choice, each option and one plain line saying what it does. */
export function holdModel(view: AllotmentView): ComputeModel["hold"] {
  const set = view.allotment?.person_hold_seconds;
  const seconds = HOLD_CHOICES.find((choice) => choice !== null && choice === set) ?? null;
  return {
    seconds,
    options: HOLD_CHOICES.map((choice) => ({
      seconds: choice,
      label: choice === null ? t("settingsPage.compute.holdOff") : t("settingsPage.compute.holdMinutes", choice / 60),
      selected: choice === seconds,
    })),
    line: seconds === null ? t("settingsPage.compute.holdLineOff") : t("settingsPage.compute.holdLineOn", seconds / 60),
  };
}

/** "$40", or "$12.50" when there are cents; the spend cap's currency formatting. */
export function money(micros: number, language: string): string {
  const cents = Math.round(micros / 10_000);
  if (cents % 100 !== 0) return usd(cents / 100, language);
  return intl
    .NumberFormat(language, { style: "currency", currency: "USD", maximumFractionDigits: 0, minimumFractionDigits: 0 })
    .format(cents / 100);
}

/** The commit an action sets: the proposal's `to_commit_micros` in its own direction, one $25 step
 * the other way (never below zero), the current commit for hold. The mock backend applies the same. */
export function commitFor(view: AllotmentView, action: AllotmentPosition): number {
  const commit = view.allotment?.commit_micros ?? 0;
  if (action === "hold") return commit;
  if (action === view.decision.position) return view.decision.to_commit_micros;
  return action === "up" ? commit + COMMIT_STEP_MICROS : Math.max(0, commit - COMMIT_STEP_MICROS);
}

/** What `target` costs a month over today's commit (negative: what it saves). */
export function monthlyChange(view: AllotmentView, target: number): number {
  const commit = view.allotment?.commit_micros ?? 0;
  return ((target - commit) / COMMIT_STEP_MICROS) * STEP_PRICE_MICROS;
}

export type DialOption = {
  position: AllotmentPosition;
  label: string;
  /** The allotment after this choice, a month. */
  allotMicros: number;
  /** "$350 a month" */
  figure: string;
  /** "costs $40 a month", "saves $40 a month", "no change" */
  change: string;
  proposed: boolean;
  /** Nothing to apply (down at no commit). */
  disabled: boolean;
};

export type MemberRow = {
  /** The member id (the row's key). */
  member: string;
  /** What the card prints: the view's display name, else the id. */
  name: string;
  /** "11 of 14 days", ", Chief Plus" when the tier is not standard. */
  detail: string;
  month: string;
  /** This month's use as a share of the allotment, "32%". */
  share: string;
  note: string;
};

export type MeterSegment = { member: string; name: string; fraction: number; month: string };

export type ReasonCard = {
  key: string;
  text: string;
  /** The position Accept applies; null when the set op has no gesture for it yet (a tier change). */
  accept: AllotmentPosition | null;
};

export type ComputeModel = {
  empty: boolean;
  sentence: string;
  proposed: AllotmentPosition;
  auto: boolean;
  /** The dial can apply nothing (the empty team). */
  locked: boolean;
  options: DialOption[];
  rows: MemberRow[];
  spares: { member: string; detail: string; month: string; note: string };
  /** "Holding at $300, Auto off" */
  holdLine: string;
  hardCap: string;
  /** The team's hold for its people's machines (drawn only where a layout asks for the control). */
  hold: { seconds: PersonHoldSeconds | null; options: HoldOption[]; line: string };
  reasons: ReasonCard[];
  meter: {
    segments: MeterSegment[];
    /** Where the allotment and the hard cap sit on the bar, 0 to 1. */
    allot: number;
    cap: number | null;
    allotLabel: string;
    capLabel: string | null;
  };
};

/** A Chief tier's name: Chief Plus and Chief Max are product names, never translated. */
const tierName = (tier: ChiefTier) =>
  tier === "plus" ? "Chief Plus" : tier === "max" ? "Chief Max" : t("settingsPage.compute.tierStandard");
/** Each dial position's button, a catalog key read when the model is made. */
const LABELS: Record<AllotmentPosition, string> = {
  down: "settingsPage.compute.scaleDown",
  hold: "settingsPage.compute.hold",
  up: "settingsPage.compute.scaleUp",
};

/** The members in the card's order: most used in the last 14 days first, then this month, then by name. */
export function sortedMembers(members: readonly MemberUse[]): MemberUse[] {
  return [...members].sort(
    (a, b) => b.usd14_micros - a.usd14_micros || b.month_micros - a.month_micros || a.member.localeCompare(b.member),
  );
}

/** The name a member is printed with: the view's display name, else the id. */
export function memberName(view: AllotmentView, member: string): string {
  return view.names?.[member] || member;
}

/** No one used Cloud at all. */
export function isEmpty(view: AllotmentView): boolean {
  return view.decision.members.every((row) => row.month_micros === 0 && row.usd14_micros === 0);
}

function changeText(micros: number, language: string, auto: boolean, position: AllotmentPosition): string {
  if (micros === 0) return t("settingsPage.compute.change.none");
  const amount = money(Math.abs(micros), language);
  if (auto)
    return position === "up"
      ? t("settingsPage.compute.change.autoUp", amount)
      : t("settingsPage.compute.change.autoDown", amount);
  return micros > 0 ? t("settingsPage.compute.change.costs", amount) : t("settingsPage.compute.change.saves", amount);
}

type ScalingKeys = Record<"up" | "down", Record<"none" | "costs" | "saves", string>>;
const SCALING: ScalingKeys = {
  up: {
    none: "settingsPage.compute.scaling.upNone",
    costs: "settingsPage.compute.scaling.upCosts",
    saves: "settingsPage.compute.scaling.upSaves",
  },
  down: {
    none: "settingsPage.compute.scaling.downNone",
    costs: "settingsPage.compute.scaling.downCosts",
    saves: "settingsPage.compute.scaling.downSaves",
  },
};
const REASON_SCALING: ScalingKeys = {
  up: {
    none: "settingsPage.compute.reasonScaling.upNone",
    costs: "settingsPage.compute.reasonScaling.upCosts",
    saves: "settingsPage.compute.reasonScaling.upSaves",
  },
  down: {
    none: "settingsPage.compute.reasonScaling.downNone",
    costs: "settingsPage.compute.reasonScaling.downCosts",
    saves: "settingsPage.compute.reasonScaling.downSaves",
  },
};

/** "scaling up costs $40 a month" (`capital`: "Scaling up ..." to start a sentence): one whole clause
 * per position and change, so a language words each its own way. */
function scalingText(micros: number, language: string, position: AllotmentPosition, capital = false): string {
  const kind = micros === 0 ? "none" : micros > 0 ? "costs" : "saves";
  const keys = capital ? REASON_SCALING : SCALING;
  return t(keys[position === "up" ? "up" : "down"][kind], money(Math.abs(micros), language));
}

/** What a reason says on its own, without the cost ("Austin passed the allotment 4 times"). */
function cause(reason: AllotmentReason, seats: number, language: string, name: (member: string) => string): string {
  switch (reason.kind) {
    case "unused":
      return reason.members.length === 1
        ? t("settingsPage.compute.cause.unusedOne", DAYS, name(reason.members[0]))
        : t("settingsPage.compute.cause.unusedSome", seats, reason.members.length, DAYS);
    case "over":
      return t("settingsPage.compute.cause.over", reason.count, name(reason.member));
    case "runaway":
      return t("settingsPage.compute.cause.runaway", name(reason.member), money(reason.rate_micros_h, language));
    case "tier":
      return t(
        "settingsPage.compute.cause.tier",
        name(reason.member),
        tierName(reason.to),
        money(reason.costs_micros, language),
      );
  }
}

const drives = (reason: AllotmentReason, position: AllotmentPosition) =>
  position === "down"
    ? reason.kind === "unused"
    : position === "up" && (reason.kind === "over" || reason.kind === "runaway");

const acceptOf = (reason: AllotmentReason): AllotmentPosition | null =>
  reason.kind === "unused" ? "down" : reason.kind === "tier" ? null : "up";

/** The one proposal sentence. */
export function proposalSentence(view: AllotmentView, language: string): string {
  const { decision, allotment } = view;
  const seats = decision.members.length;
  if (isEmpty(view)) return t("settingsPage.compute.sentence.empty", seats, money(seats * SEAT_MICROS, language));
  const snoozed = allotment?.snoozed_until != null && allotment.snoozed_until > view.as_of;
  if (decision.position === "hold")
    return snoozed
      ? t(
          "settingsPage.compute.sentence.snoozed",
          money(decision.allot_micros, language),
          day(allotment.snoozed_until!, language),
        )
      : t("settingsPage.compute.sentence.fits");
  const reason = decision.reasons.find((candidate) => drives(candidate, decision.position));
  const why = reason
    ? cause(reason, seats, language, (member) => memberName(view, member))
    : t(
        "settingsPage.compute.cause.onTrack",
        money(decision.forecast_micros, language),
        money(decision.allot_micros, language),
      );
  const auto = allotment?.mode === "auto";
  const change = monthlyChange(view, decision.to_commit_micros);
  const what = auto
    ? changeText(change, language, true, decision.position)
    : scalingText(change, language, decision.position);
  return t("settingsPage.compute.sentence.proposal", why, what);
}

function rowNote(row: MemberUse, reasons: readonly AllotmentReason[], language: string): string {
  const notes: string[] = [];
  if (row.over_share14 > 0) notes.push(t("settingsPage.compute.note.over", row.over_share14));
  for (const reason of reasons) {
    if (reason.kind === "runaway" && reason.member === row.member)
      notes.push(t("settingsPage.compute.note.runaway", money(reason.rate_micros_h, language)));
    if (reason.kind === "tier" && reason.member === row.member)
      notes.push(t("settingsPage.compute.note.tier", tierName(reason.to), money(reason.costs_micros, language)));
  }
  if (row.usd14_micros === 0) notes.push(t("settingsPage.compute.note.unused"));
  return notes.join(t("settingsPage.compute.note.separator"));
}

const percent = (fraction: number) => `${Math.round(fraction * 100)}%`;

/** Everything the card draws for `view`. */
export function computeModel(view: AllotmentView, language: string): ComputeModel {
  const { decision, allotment } = view;
  const empty = isEmpty(view);
  const commit = allotment?.commit_micros ?? 0;
  const auto = allotment?.mode === "auto";
  const proposed: AllotmentPosition = empty ? "hold" : decision.position;
  const options = POSITIONS.map((position): DialOption => {
    const target = commitFor(view, position);
    const allotMicros = decision.allot_micros - commit + target;
    return {
      position,
      label: t(LABELS[position]),
      allotMicros,
      figure: t("settingsPage.compute.perMonth", money(allotMicros, language)),
      change: changeText(monthlyChange(view, target), language, false, position),
      proposed: position === proposed,
      disabled: empty || (position !== "hold" && target === commit),
    };
  });
  const members = sortedMembers(decision.members);
  const allot = Math.max(decision.allot_micros, 1);
  const name = (member: string) => memberName(view, member);
  const rows = members.map((row): MemberRow => ({
    member: row.member,
    name: name(row.member),
    detail:
      row.tier === "standard"
        ? t("settingsPage.compute.detail", DAYS, row.active_days14)
        : t("settingsPage.compute.detailTier", DAYS, row.active_days14, tierName(row.tier)),
    month: money(row.month_micros, language),
    share: percent(row.month_micros / allot),
    note: rowNote(row, decision.reasons, language),
  }));
  const used = members.reduce((sum, row) => sum + row.month_micros, 0);
  const cap = view.hard_cap_micros;
  const scale = Math.max(decision.allot_micros, cap ?? 0, used, 1);
  return {
    empty,
    sentence: proposalSentence(view, language),
    proposed,
    auto,
    locked: empty,
    options,
    rows,
    spares: {
      member: t("settingsPage.compute.spares"),
      detail: t("settingsPage.compute.sparesDetail"),
      month: money(0, language),
      note: t("settingsPage.compute.sparesNote"),
    },
    holdLine: t(
      auto ? "settingsPage.compute.holdingAutoOn" : "settingsPage.compute.holdingAutoOff",
      money(decision.allot_micros, language),
    ),
    hardCap:
      cap === null ? t("settingsPage.compute.hardCapNone") : t("settingsPage.compute.hardCapSet", money(cap, language)),
    hold: holdModel(view),
    reasons: decision.reasons.map((reason, index): ReasonCard => {
      const accept = acceptOf(reason);
      const said = cause(reason, members.length, language, name);
      return {
        key: `${reason.kind}-${index}`,
        text: accept
          ? t(
              "settingsPage.compute.reasonThen",
              said,
              scalingText(monthlyChange(view, commitFor(view, accept)), language, accept, true),
            )
          : t("settingsPage.compute.reason", said),
        accept,
      };
    }),
    meter: {
      segments: members
        .filter((row) => row.month_micros > 0)
        .map((row) => ({
          member: row.member,
          name: name(row.member),
          fraction: row.month_micros / scale,
          month: money(row.month_micros, language),
        })),
      allot: decision.allot_micros / scale,
      cap: cap === null ? null : cap / scale,
      allotLabel: t("settingsPage.compute.allotmentAmount", money(decision.allot_micros, language)),
      capLabel: cap === null ? null : t("settingsPage.compute.hardCapAmount", money(cap, language)),
    },
  };
}
