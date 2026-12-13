/**
 * Every migration in migrations/, in order, so a store test runs against the schema production has: a new migration
 * joins every PGlite test without editing each test's list (0020 broke three tests that listed 0001-0019 by hand).
 */
const files = import.meta.glob("../../migrations/*.sql", { query: "?raw", import: "default", eager: true }) as Record<string, string>;

export const MIGRATION_FILES: ReadonlyArray<string> = Object.keys(files).sort();
export const ALL_MIGRATIONS: ReadonlyArray<string> = MIGRATION_FILES.map((file) => files[file]!);
/** Every migration except the ones whose file name starts with one of `numbers` (e.g. "0009"). */
export const migrationsWithout = (...numbers: ReadonlyArray<string>): ReadonlyArray<string> =>
  MIGRATION_FILES.filter((file) => !numbers.some((n) => file.split("/").pop()!.startsWith(`${n}_`))).map((file) => files[file]!);
