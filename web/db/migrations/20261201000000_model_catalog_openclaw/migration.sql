-- Brings a database that ran 20261007120000_model_catalog before OpenClaw was
-- added up to that seed, so the model picker lists OpenClaw before it is
-- installed. Data only and idempotent: a row a curator added keeps its own
-- value. The next publish serves the change.
INSERT INTO "catalog_overrides" ("kind", "harness_id", "model_id", "value", "author") VALUES
  ('harness', 'openclaw', NULL, '{"id":"openclaw","docsUrl":"https://github.com/openclaw/openclaw","name":"OpenClaw","brand":"openclaw","families":["openclaw"],"modelSource":"probe","position":12}'::jsonb, 'seed')
ON CONFLICT ON CONSTRAINT "catalog_overrides_target_unique" DO NOTHING;
