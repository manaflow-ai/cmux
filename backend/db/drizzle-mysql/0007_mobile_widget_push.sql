-- phase: expand
-- cmux-mobile-api widget push (cmux-next-ios/PROTOCOL.md "Widget push", `widget-push-v1`, behind WIDGET_PUSH):
-- a phone's WidgetKit push token and the hash of its widget read key, and the newest sealed widget slice each
-- of the owner's Macs left for each phone. The Worker sees ids, sizes and ciphertext only. Like every mobile
-- table each row records its build space. A Worker with WIDGET_PUSH off never reads these tables, so it may
-- deploy before this file; with the flag on and the tables missing the widget routes answer 503
-- `store.schema_outdated` and every other route keeps working.
CREATE TABLE `mobile_widget_tokens` (
	`device_id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`space` varchar(80) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT '',
	`owner_user_id` varchar(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`token` varchar(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`environment` varchar(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`topic` varchar(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`read_key_hash` varchar(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`last_pushed_at` datetime(3),
	`updated_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `mobile_widget_tokens_device_id` PRIMARY KEY(`device_id`)
);
--> statement-breakpoint
CREATE INDEX `mobile_widget_tokens_owner_idx` ON `mobile_widget_tokens` (`owner_user_id`);
--> statement-breakpoint
CREATE TABLE `mobile_widget_slices` (
	`phone_device_id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`mac_device_id` char(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`space` varchar(80) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT '',
	`owner_user_id` varchar(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`seq` bigint unsigned NOT NULL,
	`box` mediumtext CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`sig` char(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
	`stored_at` datetime(3) NOT NULL DEFAULT (CURRENT_TIMESTAMP(3)),
	CONSTRAINT `mobile_widget_slices_pkey` PRIMARY KEY(`phone_device_id`,`mac_device_id`)
);
--> statement-breakpoint
CREATE INDEX `mobile_widget_slices_mac_idx` ON `mobile_widget_slices` (`mac_device_id`);
--> statement-breakpoint
CREATE INDEX `mobile_widget_slices_owner_idx` ON `mobile_widget_slices` (`owner_user_id`);
