-- phase: expand
-- FCM registrations are separate from APNs rows and are removed by device/account deletion.
CREATE TABLE mobile_fcm_push_tokens (
  device_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  space VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT '',
  owner_user_id VARCHAR(255) NOT NULL,
  token VARCHAR(4096) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  project_id VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  package_name VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  kinds VARCHAR(128) NOT NULL,
  muted_macs TEXT NULL,
  previews BOOLEAN NULL,
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (device_id),
  KEY mobile_fcm_push_tokens_owner_idx (owner_user_id),
  KEY mobile_fcm_push_tokens_space_idx (space)
) ENGINE=InnoDB;
