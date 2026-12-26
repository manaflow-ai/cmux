-- phase: expand
-- PushKit (VoIP) registrations: a phone's second Apple token, apart from its alert row in mobile_push_tokens.
-- Read only while the mobile Worker's VOIP_PUSH_ENABLED is 1; removed by device and account deletion.
CREATE TABLE mobile_voip_push_tokens (
  device_id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  space VARCHAR(128) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT '',
  owner_user_id VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  token VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  environment VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  topic VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  muted_macs TEXT CHARACTER SET ascii COLLATE ascii_bin NULL,
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (device_id),
  KEY mobile_voip_push_tokens_owner_idx (owner_user_id),
  KEY mobile_voip_push_tokens_space_idx (space)
) ENGINE=InnoDB;
