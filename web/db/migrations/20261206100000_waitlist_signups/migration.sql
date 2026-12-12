-- Waitlist signups from cmux.com, kept in cmux's own database instead of as
-- person properties in the analytics tool. Additive: a new table that only the
-- new /api/waitlist code writes. One row per lowercased email.
CREATE TABLE IF NOT EXISTS "waitlist_signups" (
	"id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"email" text NOT NULL,
	"platforms" text[] NOT NULL,
	"location" text NOT NULL
);
--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "waitlist_signups_created_at_idx" ON "waitlist_signups" USING btree ("created_at");
--> statement-breakpoint
CREATE UNIQUE INDEX IF NOT EXISTS "waitlist_signups_email_idx" ON "waitlist_signups" USING btree ("email");
