CREATE TABLE "support_attachments" (
	"id" uuid PRIMARY KEY NOT NULL,
	"message_id" uuid NOT NULL,
	"thread_id" uuid NOT NULL,
	"idx" smallint NOT NULL,
	"name" text NOT NULL,
	"mime" text NOT NULL,
	"size" integer NOT NULL,
	"data" "bytea" NOT NULL,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL
);
--> statement-breakpoint
CREATE TABLE "support_messages" (
	"id" uuid PRIMARY KEY NOT NULL,
	"thread_id" uuid NOT NULL,
	"seq" integer NOT NULL,
	"client_id" text,
	"role" text NOT NULL,
	"body" text NOT NULL,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL
);
--> statement-breakpoint
CREATE TABLE "support_threads" (
	"id" uuid PRIMARY KEY NOT NULL,
	"owner_user_id" text NOT NULL,
	"space" text DEFAULT '' NOT NULL,
	"status" text DEFAULT 'open' NOT NULL,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL
);
--> statement-breakpoint
CREATE INDEX "support_attachments_message_idx" ON "support_attachments" USING btree ("message_id");--> statement-breakpoint
CREATE INDEX "support_attachments_thread_idx" ON "support_attachments" USING btree ("thread_id");--> statement-breakpoint
CREATE UNIQUE INDEX "support_messages_thread_seq_idx" ON "support_messages" USING btree ("thread_id","seq");--> statement-breakpoint
CREATE UNIQUE INDEX "support_messages_thread_client_idx" ON "support_messages" USING btree ("thread_id","client_id");--> statement-breakpoint
CREATE UNIQUE INDEX "support_threads_owner_space_idx" ON "support_threads" USING btree ("owner_user_id","space");