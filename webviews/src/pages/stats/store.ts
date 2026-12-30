// The Stats page's state owner: the chosen range and the summary for it. React reads it through
// `useSyncExternalStore`; a reply for a range the person already left is dropped.
import { isPageError, type PageClient } from "../shared/pageClient";
import { OWNER_SENTENCE, userMessage } from "../shared/userMessage";
import { RANGES, StatsOps, type Range, type StatsSummary } from "./types";

export interface StatsSnapshot {
  range: Range;
  summary?: StatsSummary;
  loading: boolean;
  /**
   * Why the summary did not load: the app's own message when acpmux is not answering (the app
   * words it in the person's language), else none. Kept while the next read is on its way; the page
   * reads again on its own and says so only once the failure lasts.
   */
  failed?: { message?: string };
  /** The page has no host to ask; the page says so in its own words. */
  unavailable?: boolean;
}

const defaultOffsetMinutes = (): number => -new Date().getTimezoneOffset();
const UNAVAILABLE_MESSAGES: Readonly<Record<string, typeof OWNER_SENTENCE>> = {
  "cmux.stats.unavailable": OWNER_SENTENCE,
};

export class StatsStore {
  // Nothing is on its way until the first read, so picking the default range first still reads it.
  private snapshot: StatsSnapshot = { range: RANGES[RANGES.length - 1], loading: false };
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private request = 0;

  constructor(
    private readonly client: PageClient | null,
    /** The person's UTC offset in minutes, east positive. */
    private readonly offsetMinutes: () => number = defaultOffsetMinutes,
  ) {}

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  getSnapshot = () => this.snapshot;

  start(): Promise<void> {
    return this.load(this.snapshot.range);
  }

  /** Reads the logs again, unless a read is already on its way (each one scans every log). */
  refresh(): Promise<void> {
    if (this.snapshot.loading) return Promise.resolve();
    return this.load(this.snapshot.range);
  }

  /** Asks for `range`, unless that range is already on its way. */
  setRange(range: Range): Promise<void> {
    if (range === this.snapshot.range && this.snapshot.loading) return Promise.resolve();
    return this.load(range);
  }

  private async load(range: Range): Promise<void> {
    if (!this.client) return this.set({ range, loading: false, unavailable: true });
    const id = ++this.request;
    // The last summary stays on screen while the next one loads, and so does a failure: the page reads
    // again on its own after one, and its quiet line counts from the first failure to the first answer.
    this.set({ ...this.snapshot, range, loading: true });
    try {
      const summary = await this.client.call<StatsSummary>(StatsOps.summary, {
        days: range,
        tzOffsetMinutes: this.offsetMinutes(),
      });
      if (id === this.request) this.set({ range, summary, loading: false });
    } catch (error) {
      if (id !== this.request) return;
      // acpmux's own error text is for logs: it can be English, technical or name a path.
      const unavailable = isPageError(error) && error.code === "cmux.stats.unavailable";
      this.set({
        range,
        loading: false,
        failed: { message: unavailable ? userMessage(error, UNAVAILABLE_MESSAGES) : undefined },
      });
    }
  }

  private set(snapshot: StatsSnapshot) {
    this.snapshot = snapshot;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    if (this.listenersSnapshot === null) this.listenersSnapshot = Array.from(this.listeners);
    const listeners = this.listenersSnapshot;
    for (let i = 0; i < listeners.length; i += 1) listeners[i]!();
  }
}
