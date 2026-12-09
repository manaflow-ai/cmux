import type { Refusal } from "@cloud-ts/protocol/ext/plan";

/**
 * A refusal with a code a client acts on (a plan gate, a sign-in). Thrown from a route it answers
 * `{error, code, details}` with `status`; thrown while a thread is placed it becomes the thread's
 * `error` event with the same code and details, so the client that started it shows the same card.
 */
export class Refused extends Error {
  constructor(
    readonly code: string,
    message: string,
    readonly details?: Record<string, unknown>,
    readonly status = 402,
  ) {
    super(message);
  }

  get refusal(): Refusal {
    return { code: this.code, message: this.message, ...(this.details ? { details: this.details } : {}) };
  }
}

/** The code and details of a thrown refusal, for an `error` event; nothing for any other error. */
export function refusalFields(e: unknown): { code?: string; details?: Record<string, unknown> } {
  return e instanceof Refused ? { code: e.code, ...(e.details ? { details: e.details } : {}) } : {};
}
