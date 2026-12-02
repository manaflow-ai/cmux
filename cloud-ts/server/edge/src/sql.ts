import type { SqlDb, SqlValue } from "../../control/src/sql.ts";
import type { DurableObjectStorage, SqlBinding } from "./cf.ts";

/**
 * `SqlDb` on a Durable Object's own SQLite. Synchronous like bun:sqlite, so the Store and
 * every feature run unchanged. Differences a feature can meet:
 * - no `BEGIN` / `COMMIT` / `SAVEPOINT` statements: use `transaction(fn)`;
 * - most `PRAGMA`s are refused (journal mode and durability belong to the platform);
 * - blobs come back as ArrayBuffer there; this adapter gives Uint8Array, as bun:sqlite does;
 * - integers above 2^53 lose precision (no bigint columns).
 */
export class DoSql implements SqlDb {
  rowsRead = 0;
  rowsWritten = 0;
  constructor(private readonly storage: DurableObjectStorage) {}

  private q<T>(sql: string, params: SqlValue[]): T[] {
    const cur = this.storage.sql.exec<T>(sql, ...params.map(bind));
    const rows = cur.toArray();
    this.rowsRead += cur.rowsRead;
    this.rowsWritten += cur.rowsWritten;
    return rows;
  }

  exec(sql: string) {
    this.q(sql, []);
  }
  run(sql: string, ...params: SqlValue[]) {
    this.q(sql, params);
  }
  all<T>(sql: string, ...params: SqlValue[]): T[] {
    return this.q<Record<string, unknown>>(sql, params).map(unblob) as T[];
  }
  get<T>(sql: string, ...params: SqlValue[]): T | undefined {
    return this.all<T>(sql, ...params)[0];
  }
  transaction(fn: () => void) {
    this.storage.transactionSync(fn);
  }
}

function bind(v: SqlValue): SqlBinding {
  if (typeof v === "boolean") return v ? 1 : 0;
  if (typeof v === "bigint") return Number(v);
  if (v instanceof Uint8Array) return v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength) as ArrayBuffer;
  return v;
}

function unblob(row: Record<string, unknown>): Record<string, unknown> {
  for (const k in row) if (row[k] instanceof ArrayBuffer) row[k] = new Uint8Array(row[k] as ArrayBuffer);
  return row;
}
