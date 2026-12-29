// Personalization > Customization Problems (cmux-customize `library/doctor.rs`, design
// customize-doctor.md). Leo, 2026-11-19: "cmux for themes customizations and whatnot if there's
// errant files etc that affect customizations it should be able to automatically tell the user and
// inform them". The engine finds every finding and words it; this file only decides what the card
// and the notice draw from its report.
import type { DoctorFinding, DoctorFix, DoctorReport } from "./ops";

/** Where the one-line notice draws (gallery `pages.settings-customize-doctor`): `inline`, the line and
 * a count in the card's own header only (shipped); `banner`, a warning Notice across the top of the
 * Settings column. The sidebar draws none (Lawrence 2026-11-23: the "29 things change your
 * customization" chip under the categories, "remove this thing"). */
export type DoctorTreatment = "banner" | "inline";

let treatment: DoctorTreatment = "inline";

/** The treatment the page draws. Choosing another is this one line (or the gallery's variant). */
export function doctorTreatment(): DoctorTreatment {
  return treatment;
}

/** The gallery and tests draw the page with another treatment; the app never calls this. */
export function setDoctorTreatment(next: DoctorTreatment): void {
  treatment = next;
}

/** The route focus that opens Personalization on the card (the notice's Review, the native toast). */
export const DOCTOR_FOCUS = "card.customizeDoctor";

const LINE_SUFFIX_RE = /:\d+$/;

/** The findings the person has not dismissed. */
export function openFindings(report: DoctorReport | null | undefined): DoctorFinding[] {
  const findings = report?.findings;
  if (!findings || findings.length === 0) return [];
  const out: DoctorFinding[] = [];
  for (let i = 0; i < findings.length; i += 1) {
    const finding = findings[i]!;
    if (!finding.dismissed) out.push(finding);
  }
  return out;
}

/** The problems: warnings (they break something now) not dismissed. Info findings (an unknown key,
 * a stray file) are listed under them but never counted (Leo, 2026-11-25, on "Customization Problems
 * 50": "what is this and why is it so ugly"). */
export function openProblems(report: DoctorReport | null | undefined): DoctorFinding[] {
  const findings = report?.findings;
  if (!findings || findings.length === 0) return [];
  const out: DoctorFinding[] = [];
  for (let i = 0; i < findings.length; i += 1) {
    const finding = findings[i]!;
    if (!finding.dismissed && finding.level === "warning") out.push(finding);
  }
  return out;
}

/** Whether anything draws: a problem. With none the card and the notice draw nothing, so nothing
 * broken is the start state. */
export function doctorShown(report: DoctorReport | null | undefined): boolean {
  const findings = report?.findings;
  if (!findings) return false;
  for (let i = 0; i < findings.length; i += 1) {
    const finding = findings[i]!;
    if (!finding.dismissed && finding.level === "warning") return true;
  }
  return false;
}

/** The card's order: what is not dismissed first (warnings, then info), dismissed ones last, muted. */
export function orderedFindings(report: DoctorReport): DoctorFinding[] {
  const warnings: DoctorFinding[] = [];
  const infos: DoctorFinding[] = [];
  const dismissed: DoctorFinding[] = [];
  for (let i = 0; i < report.findings.length; i += 1) {
    const finding = report.findings[i]!;
    if (finding.dismissed) dismissed.push(finding);
    else if (finding.level === "warning") warnings.push(finding);
    else infos.push(finding);
  }
  for (let i = 0; i < infos.length; i += 1) warnings.push(infos[i]!);
  for (let i = 0; i < dismissed.length; i += 1) warnings.push(dismissed[i]!);
  return warnings;
}

/** The fixes the page can run, in the CLI's order: `open` (the host opens the path) and `off` (run at
 * once), `remove` and `restore` (both asked first). A kind this page does not know draws no button. */
export function runnableFixes(finding: DoctorFinding): DoctorFix[] {
  const out: DoctorFix[] = [];
  for (let i = 0; i < finding.fixes.length; i += 1) {
    const fix = finding.fixes[i]!;
    if (RUNNABLE.has(fix.kind)) out.push(fix);
  }
  return out;
}

const RUNNABLE: ReadonlySet<string> = new Set(["open", "off", "remove", "restore"]);

/** Whether a fix asks first: every `remove` and `restore`, and any fix the CLI marks `confirm`. */
export function asksFirst(fix: DoctorFix): boolean {
  return fix.confirm || fix.kind === "remove" || fix.kind === "restore";
}

/** The route focus that opens the card with Recover's question open (the notice's Recover…). */
export const DOCTOR_RECOVER_FOCUS = "card.customizeDoctor.recover";

/** What the remove question names: the file or folder (the place without its line). */
export function removeName(finding: DoctorFinding): string {
  return finding.place.includes(":") ? finding.place.replace(LINE_SUFFIX_RE, "") : finding.place;
}
