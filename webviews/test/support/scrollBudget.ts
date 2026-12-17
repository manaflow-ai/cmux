// The scroll budget gate's arithmetic (transcript-scroll-budget-browser.test.ts): a run's rounds
// summarized per metric (median and p95 over the rounds), and the gate over them, read from
// test/scroll-budget-bands.tsv. A band row holds a metric's budget and its noise: k x sigma, sigma the
// robust successive-difference sigma of the metric over reruns of the same commit on one host class
// (scripts/cmux-next/perf_budget_band.py, which takes it from perf_changepoint.noise_sigma). A metric
// fails a run when its band row says gated and its median or its p95 is over budget + k x sigma; a
// metric whose band is wide beside its budget is not gated, and only prints. A `ratchet` row's budget
// is what the code measures now, on its way to the goal (0 forced reflows): it fails a run past it, and
// a run whose median is under budget - k x sigma, until the PR that made it faster lowers the budget
// (it only moves down). A `bound` row is a ceiling and fails only past it.
import { readFileSync } from "node:fs";

/** One round's value per metric. */
export type RoundValues = Record<string, number>;

export type MetricSummary = { metric: string; n: number; values: number[]; median: number; p95: number };

export type Band = {
  metric: string;
  unit: string;
  budget: number;
  k: number;
  sigma: number;
  n: number;
  host: string;
  gated: boolean;
  mode: "ratchet" | "bound";
};

/** The nearest-rank quantile of sorted values. */
function quantile(sorted: number[], q: number): number {
  if (sorted.length === 0) return 0;
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(sorted.length * q) - 1))]!;
}

export function summarize(rounds: RoundValues[]): MetricSummary[] {
  const metrics = [...new Set(rounds.flatMap((round) => Object.keys(round)))].sort();
  return metrics.map((metric) => {
    const values = rounds.map((round) => round[metric]).filter((value): value is number => Number.isFinite(value));
    const sorted = [...values].sort((a, b) => a - b);
    // The median of an even count is the mean of its middle two.
    const mid = sorted.length / 2;
    const median =
      sorted.length === 0 ? 0 : sorted.length % 2 ? sorted[Math.floor(mid)]! : (sorted[mid - 1]! + sorted[mid]!) / 2;
    return { metric, n: values.length, values, median, p95: quantile(sorted, 0.95) };
  });
}

export function parseBands(text: string): Map<string, Band> {
  const bands = new Map<string, Band>();
  for (const line of text.split("\n")) {
    if (!line.trim() || line.startsWith("#")) continue;
    const [metric, unit, budget, k, sigma, n, host, gated, mode] = line.split("\t");
    const numbers = [budget, k, sigma, n].map(Number);
    if (
      !metric ||
      !unit ||
      !host ||
      numbers.some((value) => !Number.isFinite(value)) ||
      !/^(yes|no)$/.test(gated ?? "") ||
      (mode !== "ratchet" && mode !== "bound")
    )
      throw new Error(`scroll-budget-bands.tsv: bad row ${JSON.stringify(line)}`);
    const [budgetN, kN, sigmaN, nN] = numbers as [number, number, number, number];
    bands.set(metric, {
      metric,
      unit,
      budget: budgetN,
      k: kN,
      sigma: sigmaN,
      n: nN,
      host,
      gated: gated === "yes",
      mode,
    });
  }
  return bands;
}

export const readBands = (file: string) => parseBands(readFileSync(file, "utf8"));

/** The limit a gated metric's median and p95 must stay at or under. */
export const limitOf = (band: Band) => band.budget + band.k * band.sigma;

export function gateFailures(summary: MetricSummary[], bands: Map<string, Band>): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const row of summary) {
    seen.add(row.metric);
    const band = bands.get(row.metric);
    if (!band) {
      out.push(`${row.metric}: no row in scroll-budget-bands.tsv (measure its band first)`);
      continue;
    }
    if (!band.gated) continue;
    const limit = limitOf(band);
    const over = [row.median > limit && `median ${row.median}`, row.p95 > limit && `p95 ${row.p95}`].filter(Boolean);
    if (over.length)
      out.push(
        `${row.metric}: ${over.join(", ")} ${band.unit} over its limit ${limit} ` +
          `(budget ${band.budget} + ${band.k} x sigma ${band.sigma}, n=${band.n} on ${band.host}); rounds ${row.values.join(", ")}`,
      );
    const floor = band.budget - band.k * band.sigma;
    if (band.mode === "ratchet" && row.median < floor)
      out.push(
        `${row.metric}: median ${row.median} ${band.unit} is under its budget ${band.budget} past the noise ` +
          `(${band.k} x sigma ${band.sigma}): faster, so lower its budget in test/scroll-budget-bands.tsv to ${row.median}`,
      );
  }
  for (const band of bands.values())
    if (band.gated && !seen.has(band.metric)) out.push(`${band.metric}: gated, but the run measured nothing`);
  return out;
}
