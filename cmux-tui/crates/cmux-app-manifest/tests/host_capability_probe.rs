//! Packaging contract for the opt-in hosted application capability probe.
use cmux_app_manifest::{effective_csp, resolve_request, validate_package_file, web_pages};
use std::path::Path;

mod apps {
    use super::*;

    #[test]
    fn hosted_app_probe_uses_the_ordinary_web_pane_without_grants() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../samples/apps/host-capability-probe");
        let report = validate_package_file(&dir, "cmux-app.v2.json");
        assert!(report.is_valid(), "{:?}", report.issues);
        let manifest = report.manifest.expect("validated manifest");
        assert!(manifest.get("scopes").is_none());
        let pages = web_pages(&manifest);
        assert_eq!(pages.len(), 1);
        let page = &pages[0];
        assert_eq!(page.interface, "cmux.pane/1");
        assert_eq!(page.url, "cmux-app://manaflow-ai.host-capability-probe/index.html");
        assert_eq!(page.csp, effective_csp(None));
        let file = resolve_request(&dir, &page.root, "/index.html").expect("packaged page");
        assert!(file.ends_with("web/index.html"));
    }
}
