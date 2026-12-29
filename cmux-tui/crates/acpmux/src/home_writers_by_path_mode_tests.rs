use super::{is_test_attr, path_segments};
use std::collections::{BTreeSet, HashSet};
use std::path::PathBuf;
use syn::spanned::Spanned;
use syn::visit::Visit;

/// #41462 review F1: every `OpenOptions` chain in `home_fs.rs` names its mode (`.mode(..)`), so
/// no helper there makes a file with the default 0666 (less the umask) and narrows it after its
/// bytes are in. `std::fs::OpenOptions` there is its Windows arm, which has no mode: the
/// owner-only creates (`owner_only`) give those files their access list.
#[test]
fn every_open_in_home_fs_names_its_mode() {
    struct Opens(Vec<(usize, String)>);
    impl<'ast> Visit<'ast> for Opens {
        fn visit_expr_method_call(&mut self, m: &'ast syn::ExprMethodCall) {
            if m.method == "open" {
                let mut methods = HashSet::new();
                let mut expr = &*m.receiver;
                while let syn::Expr::MethodCall(inner) = expr {
                    methods.insert(inner.method.to_string());
                    expr = &inner.receiver;
                }
                if let syn::Expr::Call(c) = expr
                    && let syn::Expr::Path(p) = &*c.func
                    && path_segments(&p.path) == ["OpenOptions", "new"]
                    && !methods.contains("mode")
                {
                    let chain = methods.into_iter().collect::<BTreeSet<_>>();
                    self.0.push((m.span().start().line, format!("{chain:?}")));
                }
            }
            syn::visit::visit_expr_method_call(self, m);
        }
        fn visit_item_mod(&mut self, m: &'ast syn::ItemMod) {
            if !is_test_attr(&m.attrs) {
                syn::visit::visit_item_mod(self, m);
            }
        }
        fn visit_item_fn(&mut self, f: &'ast syn::ItemFn) {
            if !is_test_attr(&f.attrs) {
                syn::visit::visit_item_fn(self, f);
            }
        }
    }
    let dir = PathBuf::from(crate::manifest_dir()).join("../acpmux-store/src/home_fs");
    let rows: Vec<String> = ["mod.rs", "ops.rs", "unix.rs"]
        .into_iter()
        .flat_map(|rel| {
            let file = syn::parse_file(&std::fs::read_to_string(dir.join(rel)).unwrap()).unwrap();
            let mut opens = Opens(Vec::new());
            opens.visit_file(&file);
            opens.0.into_iter().map(move |(line, chain)| format!("  home_fs/{rel}:{line} {chain}"))
        })
        .collect();
    assert!(
        rows.is_empty(),
        "{} OpenOptions chain(s) in home_fs.rs name no mode: give each `.mode(..)` (0600, or the \
         source's mode narrowed to it), set before any byte is written:\n{}",
        rows.len(),
        rows.join("\n")
    );
}
