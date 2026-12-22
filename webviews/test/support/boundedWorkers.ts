// Bounded worker-thread fan-out for heavy unit tests (serial fallback when workers <= 1).
import { availableParallelism } from "node:os";
import { Worker } from "node:worker_threads";

export type WorkerCountOptions = {
  envVar?: string;
  maxWorkers?: number;
  minItemsPerWorker?: number;
};

function resolveCpuBudget(): number {
  const host = Math.max(1, availableParallelism());
  const raw = process.env.CMUX_CI_CPU_BUDGET?.trim();
  if (raw && /^[1-9]\d*$/.test(raw)) {
    return Math.max(1, Math.min(host, Number.parseInt(raw, 10)));
  }
  return host;
}

/**
 * Resolves a bounded worker count for a test workload, clamped by both host parallelism and
 * `CMUX_CI_CPU_BUDGET` (when set to a positive integer).
 * - Non-integer or negative env overrides are ignored (falling back to the default).
 * - Explicit "0" or "1" selects serial execution (1).
 */
export function resolveTestWorkerCount(itemCount: number, options: WorkerCountOptions = {}): number {
  if (itemCount <= 1) return 1;
  const cpuBudget = resolveCpuBudget();
  const maxCap = Math.max(1, Math.min(cpuBudget, Math.max(1, options.maxWorkers ?? 8)));
  const minItemsPerWorker = Math.max(1, options.minItemsPerWorker ?? 1);
  const envRaw = options.envVar ? process.env[options.envVar]?.trim() : undefined;
  let requested = maxCap;
  if (envRaw && /^\d+$/.test(envRaw)) {
    const parsed = Number.parseInt(envRaw, 10);
    if (parsed <= 1) return 1;
    requested = Math.min(parsed, maxCap);
  }
  return Math.max(1, Math.min(requested, itemCount, Math.floor(itemCount / minItemsPerWorker)));
}

export type IndexedEntry<TItem> = {
  index: number;
  item: TItem;
};

export type IndexedResult<TResult> = {
  index: number;
  result: TResult;
};

export type RunBoundedWorkersOptions<TItem, TResult> = {
  workerUrl: URL | string;
  items: readonly TItem[];
  workerCount: number;
  runSerial: (items: readonly TItem[]) => Promise<TResult[]> | TResult[];
  extraWorkerData?: Record<string, unknown>;
};

/**
 * Distributes `items` across at most `workerCount` worker threads using striped (round-robin)
 * bucketing to balance variable-cost items, returning results in exact input order.
 * Rejects on worker error or any unsettled exit (including exit code 0) and always terminates
 * every spawned worker in `finally`.
 */
export async function runBoundedWorkers<TItem, TResult>({
  workerUrl,
  items,
  workerCount,
  runSerial,
  extraWorkerData,
}: RunBoundedWorkersOptions<TItem, TResult>): Promise<TResult[]> {
  if (items.length === 0) return [];
  const normalized = Number.isFinite(workerCount) ? Math.floor(workerCount) : 1;
  const actualWorkers = Math.min(Math.max(1, normalized), items.length);
  if (actualWorkers <= 1) return await runSerial(items);

  const buckets: Array<Array<IndexedEntry<TItem>>> = Array.from({ length: actualWorkers }, () => []);
  for (let index = 0; index < items.length; index += 1) {
    buckets[index % actualWorkers]!.push({ index, item: items[index]! });
  }

  const workers: Worker[] = [];
  try {
    const promises = buckets.map(
      (bucket) =>
        new Promise<Array<IndexedResult<TResult>>>((resolve, reject) => {
          const worker = new Worker(workerUrl, {
            workerData: { ...extraWorkerData, entries: bucket },
          });
          workers.push(worker);
          let settled = false;
          worker.on("message", (payload: Array<IndexedResult<TResult>>) => {
            if (settled) return;
            settled = true;
            resolve(payload);
          });
          worker.on("error", (error) => {
            if (settled) return;
            settled = true;
            reject(error);
          });
          worker.on("exit", (code) => {
            if (settled) return;
            settled = true;
            reject(new Error(`Test worker exited with code ${code} before posting a result`));
          });
        }),
    );

    const chunks = await Promise.all(promises);
    const out = Array.from<TResult>({ length: items.length });
    for (const chunk of chunks) {
      for (const { index, result } of chunk) {
        out[index] = result;
      }
    }
    return out;
  } finally {
    await Promise.allSettled(workers.map((worker) => worker.terminate()));
  }
}
