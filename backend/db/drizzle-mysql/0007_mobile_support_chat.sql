-- phase: expand
-- cmux-mobile-api (cmux-next-ios/backend) support chat (cmux-next-ios/PROTOCOL.md "Support chat"): one thread per
-- owner key and build space, its messages in order, and the user's attachments as bytes (the Worker has no blob
-- store; at most 3 x 1.5 MiB per message). Read and written by cmux-next-ios/backend/src/support-store.ts.
CREATE TABLE `mobile_support_threads` (
	`id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`owner_user_id` varchar(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`space` varchar(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT '',
	`status` varchar(8) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'open',
	`created_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `mobile_support_threads_id` PRIMARY KEY(`id`),
	CONSTRAINT `mobile_support_threads_owner_space_idx` UNIQUE(`owner_user_id`,`space`)
);
--> statement-breakpoint
CREATE TABLE `mobile_support_messages` (
	`id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`thread_id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`seq` int NOT NULL,
	`client_id` varchar(128) CHARACTER SET ascii COLLATE ascii_bin,
	`role` varchar(8) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`body` mediumtext CHARACTER SET utf8mb4 NOT NULL,
	`created_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `mobile_support_messages_id` PRIMARY KEY(`id`),
	CONSTRAINT `mobile_support_messages_thread_seq_idx` UNIQUE(`thread_id`,`seq`),
	CONSTRAINT `mobile_support_messages_thread_client_idx` UNIQUE(`thread_id`,`client_id`)
);
--> statement-breakpoint
CREATE TABLE `mobile_support_attachments` (
	`id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`message_id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`thread_id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`idx` smallint NOT NULL,
	`name` varchar(255) CHARACTER SET utf8mb4 NOT NULL,
	`mime` varchar(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`size` int NOT NULL,
	`data` mediumblob NOT NULL,
	`created_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `mobile_support_attachments_id` PRIMARY KEY(`id`)
);
--> statement-breakpoint
CREATE INDEX `mobile_support_attachments_message_idx` ON `mobile_support_attachments` (`message_id`);
--> statement-breakpoint
CREATE INDEX `mobile_support_attachments_thread_idx` ON `mobile_support_attachments` (`thread_id`);
