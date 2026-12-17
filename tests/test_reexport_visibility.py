#!/usr/bin/env python3
"""scripts/cmux-next/reexport-visibility.py: a `use` re-export wider than the item it names (rustc E0364/E0365) is
named from the source text, with no build; the repository's own Rust has none.

Leo, 2026-11-29: "this is lint level stuff you would've seen block scompiles and thereforeshouldnt merge".
cmux#67401's `pub(super) use chat_name::ChatName;` for a `pub(super) struct ChatName` stopped cmux-tui compiling on
feat-cmux-next until #67967.
"""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("reexport_visibility", ROOT / "scripts/cmux-next/reexport-visibility.py")
rv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rv)


def crate(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    (root / "c" / "Cargo.toml").parent.mkdir(parents=True)
    (root / "c" / "Cargo.toml").write_text('[package]\nname = "c"\n')
    for rel, text in files.items():
        path = root / "c" / "src" / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    return root / "c" / "src"


class ReexportVisibility(unittest.TestCase):
    def test_the_67401_shape_is_named(self):
        src = crate({
            "lib.rs": "mod cli;\n",
            "cli.rs": "mod start;\npub(crate) fn f(_: start::ChatName) {}\n",
            "cli/start.rs": "mod chat_name;\npub(super) use chat_name::ChatName;\n",
            "cli/start/chat_name.rs": "#[derive(Clone)]\npub(super) struct ChatName {\n    pub name: String,\n}\n",
        })
        found = rv.check(src / "cli/start.rs")
        self.assertEqual(len(found), 1, found)
        self.assertIn(":2: re-export of ChatName is visible in crate::cli but ChatName is pub(super)", found[0])

    def test_the_67967_fix_and_other_legal_shapes_pass(self):
        src = crate({
            "lib.rs": "mod cli;\npub use cli::Open;\n",
            "cli.rs": "mod start;\nmod inner { pub struct Hidden; }\npub(crate) use inner::Hidden;\n"
                      "pub use start::Open;\npub(crate) use start::{Named as Renamed, *};\n",
            "cli/start.rs": "mod chat_name;\npub(super) use chat_name::ChatName;\npub use chat_name::Open;\n"
                            "pub(crate) use self::chat_name::Crate;\npub(super) use std::fmt::Debug;\n"
                            "pub(super) use chat_name::{Named, private_fn as _};\n",
            "cli/start/chat_name.rs": "pub(in crate::cli) struct ChatName;\npub struct Open;\npub(crate) enum Crate {}\n"
                                      "// pub(self) struct Named;\npub(in crate::cli) const fn Named() {}\n"
                                      "fn helper() { struct Local; }\n",
        })
        for rel in ("lib.rs", "cli.rs", "cli/start.rs"):
            self.assertEqual(rv.check(src / rel), [], rel)

    def test_a_private_item_and_a_crate_item_reexported_as_pub_are_named(self):
        src = crate({
            "lib.rs": "mod a;\npub use a::{Private, Crate};\n",
            "a.rs": "struct Private;\npub(crate) async fn Crate() {}\n",
        })
        found = rv.check(src / "lib.rs")
        self.assertEqual(len(found), 2, found)
        self.assertIn("re-export of Private is pub but Private is private", found[0])
        self.assertIn("re-export of Crate is pub but Crate is pub(crate)", found[1])

    def test_mod_rs_layout_resolves(self):
        src = crate({
            "main.rs": "mod a;\n",
            "a/mod.rs": "mod b;\npub(crate) use b::Item;\n",
            "a/b.rs": "pub(super) struct Item;\n",
        })
        self.assertEqual(len(rv.check(src / "a/mod.rs")), 1)

    def test_path_module_layout_resolves(self):
        src = crate({
            "lib.rs": "mod hub;\n",
            "hub/mod.rs": "mod model_probe;\n",
            "hub/model_probe.rs": "#[cfg(unix)]\npub(super) use early_options::EndGroupOnDrop;\n"
                                  '#[path = "probe_early_options.rs"]\nmod early_options;\n',
            "hub/probe_early_options.rs": "pub(super) struct EndGroupOnDrop;\n",
            "hub/model_probe/early_options.rs": "pub struct EndGroupOnDrop;\n",
        })
        probe = src / "hub/model_probe.rs"
        found = rv.check(probe)
        self.assertEqual(len(found), 1, found)
        self.assertIn(":2: re-export of EndGroupOnDrop is visible in crate::hub but EndGroupOnDrop is pub(super)", found[0])
        (src / "hub/probe_early_options.rs").write_text("pub(in crate::hub) struct EndGroupOnDrop;\n")
        self.assertEqual(rv.check(probe), [])

    def test_nested_path_uses_the_declared_parent_scope(self):
        src = crate({
            "lib.rs": "mod server;\n",
            "server.rs": "mod attach;\n",
            "server/attach.rs": '#[path = "agent_start.rs"]\npub(super) mod start;\n',
            "server/agent_start.rs": '#[path = "agent_prewarm.rs"]\npub(crate) mod prewarm;\n'
                                     "pub(super) use prewarm::prewarm;\n",
            "server/agent_prewarm.rs": "pub(in crate::server::attach) fn prewarm() {}\n",
        })
        start = src / "server/agent_start.rs"
        self.assertEqual(rv.check(start), [])
        start.write_text(start.read_text().replace("pub(super) use", "pub(crate) use"))
        found = rv.check(start)
        self.assertEqual(len(found), 1, found)
        self.assertIn("in crate::server::attach::start::prewarm", found[0])

    def test_unresolved_path_does_not_fall_back_to_a_namesake(self):
        src = crate({
            "lib.rs": '#[path = "generated.rs"]\npub(crate) mod child;\npub use child::Item;\n',
            "child.rs": "pub(super) struct Item;\n",
        })
        self.assertEqual(rv.check(src / "lib.rs"), [])

    def test_the_repository_has_none(self):
        found = [f for path in rv.tree_files(ROOT) for f in rv.check(path)]
        self.assertEqual(found, [], "\n".join(found[:20]))


if __name__ == "__main__":
    unittest.main()
