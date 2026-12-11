-- phase: expand
-- cmux-next feature flags (PlanetScale Vitess): flag metadata, per-environment targeting configs,
-- subject overrides, reusable audience segments, and an append-only revision log for audit and rollback.
-- No foreign keys, triggers, or CHECK constraints (application layer enforces integrity).
CREATE TABLE `feature_flags` (
	`flag_key` varchar(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`kind` varchar(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`description` varchar(512) NOT NULL,
	`owner` varchar(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`review_by` varchar(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`status` varchar(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'active',
	`tags` json NOT NULL,
	`default_value` json NOT NULL,
	`created_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	`updated_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	`archived_at` datetime(3),
	CONSTRAINT `feature_flags_pkey` PRIMARY KEY(`flag_key`)
);
--> statement-breakpoint
CREATE INDEX `feature_flags_status_review` ON `feature_flags` (`status`,`review_by`);
--> statement-breakpoint
CREATE TABLE `feature_flag_configs` (
	`flag_key` varchar(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`env` varchar(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`enabled` boolean NOT NULL DEFAULT false,
	`off_value` json NOT NULL,
	`bucketing_unit` varchar(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'install_id',
	`salt` varchar(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`rules` json NOT NULL,
	`fallthrough` json NOT NULL,
	`prerequisites` json NOT NULL,
	`schedule` json,
	`revision` int NOT NULL DEFAULT 1,
	`updated_by` varchar(128) NOT NULL,
	`updated_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `feature_flag_configs_pkey` PRIMARY KEY(`flag_key`,`env`)
);
--> statement-breakpoint
CREATE INDEX `feature_flag_configs_env` ON `feature_flag_configs` (`env`,`updated_at`);
--> statement-breakpoint
CREATE TABLE `feature_flag_overrides` (
	`flag_key` varchar(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`env` varchar(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`subject_type` varchar(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`subject_id` varchar(191) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`value` json NOT NULL,
	`variant` varchar(64) CHARACTER SET ascii COLLATE ascii_bin,
	`payload` json,
	`reason` varchar(256) NOT NULL,
	`expires_at` datetime(3),
	`updated_by` varchar(128) NOT NULL,
	`updated_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `feature_flag_overrides_pkey` PRIMARY KEY(`flag_key`,`env`,`subject_type`,`subject_id`)
);
--> statement-breakpoint
CREATE INDEX `feature_flag_overrides_env` ON `feature_flag_overrides` (`env`,`flag_key`);
--> statement-breakpoint
CREATE TABLE `feature_flag_segments` (
	`segment_key` varchar(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`description` varchar(512) NOT NULL,
	`rules` json NOT NULL,
	`updated_by` varchar(128) NOT NULL,
	`updated_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `feature_flag_segments_pkey` PRIMARY KEY(`segment_key`)
);
--> statement-breakpoint
CREATE TABLE `feature_flag_revisions` (
	`id` varchar(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`flag_key` varchar(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`env` varchar(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`revision` int NOT NULL,
	`snapshot` json NOT NULL,
	`actor` varchar(128) NOT NULL,
	`actor_kind` varchar(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`reason` varchar(512) NOT NULL,
	`created_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `feature_flag_revisions_pkey` PRIMARY KEY(`id`)
);
--> statement-breakpoint
CREATE UNIQUE INDEX `feature_flag_revisions_lookup` ON `feature_flag_revisions` (`flag_key`,`env`,`revision`);
