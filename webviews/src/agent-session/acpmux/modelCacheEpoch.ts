// Single versioned epoch contract for browser-side model and harness caches (modelCatalog,
// harnessProfiles, resolvedDefaults, resolvedAliases). Keeping all derived model/profile caches
// under one epoch guarantees that an app update (newer bundled catalog) or schema bump sweeps
// stale cached modes, reasoning options, resolved aliases, and outdated catalogs automatically
// instead of replaying old-version state forever.

export const MODEL_CACHE_SCHEMA_VERSION = 1;

let activeEpoch = `v${MODEL_CACHE_SCHEMA_VERSION}`;

export function modelCacheEpoch(generatedAt?: string): string {
  return generatedAt ? `v${MODEL_CACHE_SCHEMA_VERSION}:${generatedAt}` : activeEpoch;
}

export function setBundledCatalogEpoch(generatedAt: string): void {
  if (generatedAt) activeEpoch = `v${MODEL_CACHE_SCHEMA_VERSION}:${generatedAt}`;
}

export function currentModelCacheEpoch(): string {
  return activeEpoch;
}

/// True when both `candidate` and `baseline` are valid ISO-8601 timestamps and `candidate` is
/// strictly older than `baseline`. Non-ISO strings return false so synthetic test labels are never
/// rejected accidentally, while real older cached catalogs always lose to a newer bundled catalog.
export function isOlderCatalogTimestamp(candidate: string | undefined, baseline: string | undefined): boolean {
  if (!candidate || !baseline) return false;
  const candidateMs = Date.parse(candidate);
  const baselineMs = Date.parse(baseline);
  return Number.isFinite(candidateMs) && Number.isFinite(baselineMs) && candidateMs < baselineMs;
}

type EpochEnvelope<T> = { epoch: string; value: T };

function isEnvelope<T>(raw: unknown): raw is EpochEnvelope<T> {
  return (
    typeof raw === "object" &&
    raw !== null &&
    !Array.isArray(raw) &&
    typeof (raw as Partial<EpochEnvelope<T>>).epoch === "string" &&
    "value" in raw
  );
}

/// Reads an epoch-stamped cache entry. Any legacy unversioned value or entry from an older epoch
/// is discarded (and removed from storage) so stale derived model/profile state never leaks across
/// app upgrades.
export function readEpochCache<T>(
  storage: Pick<Storage, "getItem" | "removeItem"> | undefined,
  key: string,
  expectedEpoch: string = activeEpoch,
): T | undefined {
  if (!storage) return undefined;
  try {
    const raw = storage.getItem(key);
    if (!raw) return undefined;
    const parsed: unknown = JSON.parse(raw);
    if (isEnvelope<T>(parsed) && parsed.epoch === expectedEpoch) return parsed.value;
    storage.removeItem(key);
  } catch {
    try {
      storage.removeItem(key);
    } catch {
      // Storage unavailable or read-only.
    }
  }
  return undefined;
}

export function writeEpochCache<T>(
  storage: Pick<Storage, "setItem"> | undefined,
  key: string,
  value: T,
  epoch: string = activeEpoch,
): void {
  if (!storage) return;
  try {
    storage.setItem(key, JSON.stringify({ epoch, value } satisfies EpochEnvelope<T>));
  } catch {
    // Storage unavailable or full: live state stays in memory.
  }
}
