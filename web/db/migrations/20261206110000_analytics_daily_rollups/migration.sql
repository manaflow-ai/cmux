-- Anonymous daily usage counts copied from PostHog, so usage history survives
-- a later deletion of raw, person-linked events. No identifier or IP address
-- column. Additive: new tables that only the new rollup cron reads and writes.
CREATE TABLE IF NOT EXISTS "analytics_daily_rollups" (
	"day" date NOT NULL,
	"event" text NOT NULL,
	"lib" text NOT NULL,
	"app_version" text NOT NULL,
	"os" text NOT NULL,
	"country" text NOT NULL,
	"events" bigint NOT NULL,
	"users" bigint NOT NULL
);
--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "analytics_daily_rollups_day_idx" ON "analytics_daily_rollups" USING btree ("day");
--> statement-breakpoint
CREATE TABLE IF NOT EXISTS "analytics_rollup_days" (
	"day" date PRIMARY KEY NOT NULL,
	"rows" integer NOT NULL,
	"rolled_at" timestamp with time zone DEFAULT now() NOT NULL
);
