-- Reserve collision-free production team /20 ranges before provider creation.
-- A reservation intentionally survives a failed provider create so retries keep
-- the same range.
CREATE TABLE IF NOT EXISTS "cloud_vm_team_network_cidrs" (
  "id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,
  "team_id" text NOT NULL,
  "provider" "vm_provider" NOT NULL,
  "cidr" text NOT NULL,
  "created_at" timestamp with time zone DEFAULT now() NOT NULL,
  "updated_at" timestamp with time zone DEFAULT now() NOT NULL
);
--> statement-breakpoint
CREATE UNIQUE INDEX IF NOT EXISTS "cloud_vm_team_network_cidrs_team_provider_unique"
  ON "cloud_vm_team_network_cidrs" ("team_id", "provider");
--> statement-breakpoint
CREATE UNIQUE INDEX IF NOT EXISTS "cloud_vm_team_network_cidrs_provider_cidr_unique"
  ON "cloud_vm_team_network_cidrs" ("provider", "cidr");
