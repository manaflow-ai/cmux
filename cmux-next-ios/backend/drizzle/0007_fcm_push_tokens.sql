CREATE TABLE "fcm_push_tokens" (
  "device_id" uuid PRIMARY KEY NOT NULL,
  "space" text NOT NULL DEFAULT '',
  "owner_user_id" text NOT NULL,
  "token" text NOT NULL,
  "project_id" text NOT NULL,
  "package_name" text NOT NULL,
  "kinds" text NOT NULL,
  "muted_macs" text,
  "previews" boolean,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL
);
--> statement-breakpoint
CREATE INDEX "fcm_push_tokens_owner_idx" ON "fcm_push_tokens" ("owner_user_id");
