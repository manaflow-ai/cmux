#!/usr/bin/env python3
"""Regression tests for SDK schema and runtime-inventory consistency."""

from __future__ import annotations

import copy
import importlib.util
import tempfile
import unittest
from unittest import mock
from pathlib import Path


SCRIPT = Path(__file__).with_name("check-sdk-schema.py")
SPEC = importlib.util.spec_from_file_location("check_sdk_schema", SCRIPT)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError(f"cannot load {SCRIPT}")
CHECKER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECKER)


class DuplicateKeyTests(unittest.TestCase):
    def test_duplicate_object_keys_are_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "duplicate.json"
            path.write_text('{"event": 1, "event": 2}\n', encoding="utf-8")
            with self.assertRaisesRegex(CHECKER.SdkSchemaError, "duplicate JSON"):
                CHECKER.load_json(path)


class LiveSchemaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.document = CHECKER.load_json(CHECKER.SPEC / "sdk-schema.json")
        cls.schema = CHECKER.load_json(CHECKER.SPEC / "sdk-schema.schema.json")
        cls.inventory = CHECKER.load_json(CHECKER.SPEC / "inventory.json")
        cls.ir = CHECKER.load_ir(CHECKER.SPEC / "sdk-schema.json")

    def validate(self, document: dict, inventory: dict) -> None:
        ir = CHECKER.load_ir_document(document)
        CHECKER.validate_sdk_ir(ir, document, self.schema, inventory)

    def test_live_schema_matches_runtime_inventory(self) -> None:
        CHECKER.validate_sdk_ir(
            self.ir,
            self.document,
            self.schema,
            self.inventory,
        )

    def test_protocol_key_input_maps_to_the_named_terminal_key_input_type(self) -> None:
        runtime_field = CHECKER.runtime_command_fields()["clear-history"]["fallback_key"]
        schema_type = self.ir.command("clear-history")["request"]["fields"][
            "fallback_key"
        ]["type"]
        self.assertEqual(
            CHECKER._runtime_type_shape(runtime_field.rust_type),
            "ref<TerminalKeyInput>",
        )
        self.assertEqual(
            CHECKER._schema_type_shape(schema_type, self.ir.types),
            "ref<TerminalKeyInput>",
        )

    def test_fieldless_struct_variant_has_no_request_fields(self) -> None:
        # `ReleaseWorkspaceNames {},` is one line with no fields (#53137).
        self.assertEqual(
            CHECKER.runtime_command_fields()["release-workspace-names"], {}
        )

    def test_delta_cursor_maps_to_the_named_since_type(self) -> None:
        runtime_field = CHECKER.runtime_command_fields()["list-workspaces"]["since"]
        self.assertEqual(
            CHECKER._runtime_type_shape(
                CHECKER._unwrap_rust_option(runtime_field.rust_type)[0]
            ),
            "ref<ListWorkspacesSince>",
        )

    def test_have_maps_to_the_named_list_workspaces_have_type(self) -> None:
        runtime_field = CHECKER.runtime_command_fields()["list-workspaces"]["have"]
        self.assertEqual(
            CHECKER._runtime_type_shape(
                CHECKER._unwrap_rust_option(runtime_field.rust_type)[0]
            ),
            "ref<ListWorkspacesHave>",
        )

    def test_boxed_command_request_uses_its_named_struct_fields(self) -> None:
        fields = CHECKER.runtime_command_fields()["create-surface-with-receipt"]

        self.assertEqual(set(fields), {
            "operation",
            "origin",
            "receipt",
            "idempotency_key",
            "selectors",
            "selector_fallbacks",
            "pane",
            "workspace",
            "argv",
            "cwd",
            "url",
            "width",
            "cols",
            "rows",
        })
        self.assertEqual(
            CHECKER._runtime_type_shape(fields["selectors"].rust_type),
            "ref<ResourceSelectors>",
        )

    def test_a_struct_variant_with_no_fields_has_no_request_fields(self) -> None:
        # `ReleaseWorkspaceNames {},` in the Command enum (base went red on it, 2026-11-24).
        self.assertEqual(CHECKER.runtime_command_fields()["release-workspace-names"], {})

    def test_struct_fields_accept_restricted_visibility(self) -> None:
        fields = CHECKER._parse_rust_fields(
            "    pub(super) conversation: String,\n"
            "    pub(crate) limit: Option<u32>,\n"
            "    pub(in crate::server) cursor: Option<String>,\n"
            "    pub id: u64,\n"
            "    plain: bool,\n",
            "Rust struct Fixture",
        )
        self.assertEqual(
            {name: field.rust_type for name, field in fields.items()},
            {
                "conversation": "String",
                "limit": "Option<u32>",
                "cursor": "Option<String>",
                "id": "u64",
                "plain": "bool",
            },
        )

    def test_struct_fields_skip_lint_attributes(self) -> None:
        fields = CHECKER._parse_rust_fields(
            "    #[serde(default)]\n"
            "    #[allow(dead_code)]\n"
            "    ignored: bool,\n"
            "    #[expect(dead_code, reason = \"wire only\")]\n"
            "    kept: u64,\n",
            "Rust struct Fixture",
        )
        self.assertEqual(
            {name: (field.rust_type, field.attributes) for name, field in fields.items()},
            {"ignored": ("bool", ("default",)), "kept": ("u64", ())},
        )

    def test_struct_fields_use_serde_rename_as_the_wire_name(self) -> None:
        fields = CHECKER._parse_rust_fields(
            '    #[serde(default, rename = "input_id", alias = "key")]\n'
            "    key: Option<String>,\n",
            "Rust struct Fixture",
        )
        self.assertEqual(sorted(fields), ["input_id"])
        self.assertEqual(fields["input_id"].rust_name, "key")
        self.assertEqual(CHECKER._runtime_field_aliases(fields["input_id"]), set())

    def test_an_alias_other_than_the_rust_name_is_still_reported(self) -> None:
        fields = CHECKER._parse_rust_fields(
            '    #[serde(default, rename = "input_id", alias = "key", alias = "old_id")]\n'
            "    key: Option<String>,\n",
            "Rust struct Fixture",
        )
        self.assertEqual(CHECKER._runtime_field_aliases(fields["input_id"]), {"old_id"})

        runtime = CHECKER.runtime_command_fields()
        surface = runtime["send"]["surface"]
        runtime["send"]["surface"] = CHECKER.RuntimeField(
            surface.rust_name,
            surface.wire_name,
            surface.rust_type,
            (*surface.attributes, 'alias = "old_surface"'),
        )
        with mock.patch.object(CHECKER, "runtime_command_fields", return_value=runtime):
            with self.assertRaisesRegex(CHECKER.SdkSchemaError, "alias drift for send.surface.*old_surface"):
                self.validate(copy.deepcopy(self.document), self.inventory)

    def test_struct_fields_leave_out_a_field_that_serde_skips(self) -> None:
        fields = CHECKER._parse_rust_fields(
            "    #[serde(default)]\n"
            "    place: Option<TabPlaceRequest>,\n"
            "    #[serde(skip)]\n"
            "    hole: Option<u64>,\n"
            "    #[serde(default, skip_serializing_if = \"Option::is_none\")]\n"
            "    kept: Option<u64>,\n",
            "Rust struct Fixture",
        )
        self.assertEqual(sorted(fields), ["kept", "place"])

    def test_the_place_of_a_create_request_maps_to_its_named_type(self) -> None:
        commands = CHECKER.runtime_command_fields()
        for command in ("new-tab", "new-conversation-tab", "new-frontend-browser-tab"):
            with self.subTest(command=command):
                self.assertEqual(
                    CHECKER._runtime_type_shape(commands[command]["place"].rust_type),
                    "ref<TabPlace>",
                )
                self.assertNotIn("hole", commands[command])

    def test_handler_module_request_uses_its_struct_and_flattened_key(self) -> None:
        fields = CHECKER.runtime_command_fields()["move-bookmark"]
        self.assertEqual(
            set(fields), {"origin", "mutation_id", "bookmark", "parent", "index"}
        )

    def test_missing_command_is_rejected(self) -> None:
        document = copy.deepcopy(self.document)
        document["commands"].pop("ping")
        with self.assertRaisesRegex(CHECKER.SdkSchemaError, "SDK command drift"):
            self.validate(document, self.inventory)

    def test_wrong_command_authority_is_rejected(self) -> None:
        document = copy.deepcopy(self.document)
        document["commands"]["ping"]["authority"] = "frontend"
        with self.assertRaisesRegex(CHECKER.SdkSchemaError, "authority drift"):
            self.validate(document, self.inventory)

    def test_missing_request_field_is_rejected(self) -> None:
        document = copy.deepcopy(self.document)
        document["commands"]["send"]["request"]["fields"].pop("surface")
        with self.assertRaisesRegex(CHECKER.SdkSchemaError, "request field"):
            self.validate(document, self.inventory)

    def test_wrong_request_field_presence_is_rejected(self) -> None:
        document = copy.deepcopy(self.document)
        document["commands"]["send"]["request"]["fields"]["paste"]["presence"] = "required"
        with self.assertRaisesRegex(CHECKER.SdkSchemaError, "presence drift"):
            self.validate(document, self.inventory)

    def test_wrong_request_field_type_is_rejected(self) -> None:
        document = copy.deepcopy(self.document)
        document["commands"]["resize-surface"]["request"]["fields"]["cols"]["type"] = {
            "kind": "scalar",
            "name": "uint32",
        }
        with self.assertRaisesRegex(CHECKER.SdkSchemaError, "type drift"):
            self.validate(document, self.inventory)

    def test_wrong_flattened_request_alias_is_rejected(self) -> None:
        document = copy.deepcopy(self.document)
        document["commands"]["create-workspace"]["request"]["fields"][
            "expected_revision"
        ]["aliases"] = []
        with self.assertRaisesRegex(CHECKER.SdkSchemaError, "alias drift"):
            self.validate(document, self.inventory)

    def test_wrong_event_stream_is_rejected(self) -> None:
        document = copy.deepcopy(self.document)
        document["events"]["bell"]["streams"] = ["attach-byte"]
        with self.assertRaisesRegex(CHECKER.SdkSchemaError, "event stream drift"):
            self.validate(document, self.inventory)


if __name__ == "__main__":
    unittest.main()
