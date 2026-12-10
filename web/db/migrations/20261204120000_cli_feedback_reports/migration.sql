-- Reports sent with `cmux feedback`, kept in cmux's own database as well as in
-- the feedback tracker. Additive: a new table no existing reader or writer uses.
CREATE TABLE IF NOT EXISTS "cli_feedback_reports" (
	"id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"type" text NOT NULL,
	"title" text NOT NULL,
	"body" text NOT NULL,
	"email" text,
	"cli_version" text NOT NULL,
	"os" text NOT NULL,
	"arch" text NOT NULL,
	"agent" text,
	"tracker_status" text NOT NULL,
	"tracker_id" text,
	"similar_count" integer
);
--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "cli_feedback_reports_created_at_idx" ON "cli_feedback_reports" USING btree ("created_at");
