// The durable alert dedupe ledger (table `cloud_vm_alert_states`, kept under its old name): one row
// per alert key, a delivery lease so concurrent cron runs send once, and a 24 h reminder window.
// Used by the coderouter alerts cron.
import { and, eq, sql } from "drizzle-orm";
import { randomUUID } from "node:crypto";
import type { cloudDb } from "../../db/client";
import { cloudVmAlertStates } from "../../db/schema";
import type { AlertInput } from "./alerts";

const ALERT_REMINDER_WINDOW_MS = 24 * 60 * 60 * 1_000;
const ALERT_DELIVERY_LEASE_MS = 5 * 60 * 1_000;

export type AlertStateStore = {
  readonly claim: (input: AlertInput, now: Date) => Promise<string | null>;
  readonly acknowledge: (key: string, leaseId: string, now: Date) => Promise<void>;
  readonly clear: (key: string, now: Date) => Promise<void>;
  /** Drop a delivery lease that did not send, keeping the alert active, so the next run can retry. */
  readonly release?: (key: string, leaseId: string, now: Date) => Promise<void>;
};

export function durableAlertStateStore(db: ReturnType<typeof cloudDb>): AlertStateStore {
  return {
    claim: async (input, now) => {
      const reminderBefore = new Date(now.getTime() - ALERT_REMINDER_WINDOW_MS);
      const leaseId = randomUUID();
      const leaseUntil = new Date(now.getTime() + ALERT_DELIVERY_LEASE_MS);
      const rows = await db.execute(sql`
        insert into "cloud_vm_alert_states"
          ("alert_key", "active", "severity", "delivery_lease_id", "delivery_lease_until", "updated_at")
        values (
          ${input.key}, true, ${input.severity}, ${leaseId},
          ${leaseUntil.toISOString()}::timestamptz, ${now.toISOString()}::timestamptz
        )
        on conflict ("alert_key") do update set
          "active" = true,
          "severity" = excluded."severity",
          "delivery_lease_id" = excluded."delivery_lease_id",
          "delivery_lease_until" = excluded."delivery_lease_until",
          "updated_at" = excluded."updated_at"
        where (
          "cloud_vm_alert_states"."active" = false
          or (${input.severity} = 'critical' and "cloud_vm_alert_states"."severity" <> 'critical')
          or "cloud_vm_alert_states"."last_sent_at" is null
          or "cloud_vm_alert_states"."last_sent_at" < ${reminderBefore.toISOString()}::timestamptz
        )
          and (
            "cloud_vm_alert_states"."delivery_lease_until" is null
            or "cloud_vm_alert_states"."delivery_lease_until" < ${now.toISOString()}::timestamptz
            or (${input.severity} = 'critical' and "cloud_vm_alert_states"."severity" <> 'critical')
          )
        returning "delivery_lease_id"
      `);
      return rows[0]?.delivery_lease_id === leaseId ? leaseId : null;
    },
    acknowledge: async (key, leaseId, now) => {
      await db
        .update(cloudVmAlertStates)
        .set({
          lastSentAt: now,
          deliveryLeaseId: null,
          deliveryLeaseUntil: null,
          updatedAt: now,
        })
        .where(and(
          eq(cloudVmAlertStates.alertKey, key),
          eq(cloudVmAlertStates.deliveryLeaseId, leaseId),
        ));
    },
    release: async (key, leaseId, now) => {
      await db
        .update(cloudVmAlertStates)
        .set({ deliveryLeaseId: null, deliveryLeaseUntil: null, updatedAt: now })
        .where(and(
          eq(cloudVmAlertStates.alertKey, key),
          eq(cloudVmAlertStates.deliveryLeaseId, leaseId),
        ));
    },
    clear: async (key, now) => {
      await db
        .update(cloudVmAlertStates)
        .set({ active: false, deliveryLeaseId: null, deliveryLeaseUntil: null, updatedAt: now })
        .where(eq(cloudVmAlertStates.alertKey, key));
    },
  };
}
