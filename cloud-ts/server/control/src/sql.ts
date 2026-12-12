import { Database } from "bun:sqlite";

export type SqlValue = string | number | bigint | boolean | null | Uint8Array;

/**
 * The only database surface the control plane and its features use. Synchronous, SQLite
 * dialect. `BunSql` implements it on bun:sqlite; a Durable Object implements it on
 * `ctx.storage.sql` (also synchronous SQLite), so feature code runs unchanged in both.
 * Features create their own tables in `init` with `CREATE TABLE IF NOT EXISTS <feature>_…`.
 */
export interface SqlDb {
  exec(sql: string): void;
  run(sql: string, ...params: SqlValue[]): void;
  all<T>(sql: string, ...params: SqlValue[]): T[];
  get<T>(sql: string, ...params: SqlValue[]): T | undefined;
  transaction(fn: () => void): void;
}

export class BunSql implements SqlDb {
  readonly db: Database;
  private cache = new Map<string, ReturnType<Database["query"]>>();
  constructor(path: string) {
    this.db = new Database(path, { create: true });
    this.db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
  }
  private q(sql: string) {
    let s = this.cache.get(sql);
    if (!s) this.cache.set(sql, (s = this.db.query(sql)));
    return s;
  }
  exec(sql: string) {
    this.db.exec(sql);
  }
  run(sql: string, ...params: SqlValue[]) {
    this.q(sql).run(...(params as never[]));
  }
  all<T>(sql: string, ...params: SqlValue[]): T[] {
    return this.q(sql).all(...(params as never[])) as T[];
  }
  get<T>(sql: string, ...params: SqlValue[]): T | undefined {
    return (this.q(sql).get(...(params as never[])) ?? undefined) as T | undefined;
  }
  transaction(fn: () => void) {
    this.db.transaction(fn)();
  }
}
