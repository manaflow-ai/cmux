//! Generates the route table from the spec `cmux-cloud-client` is generated from, into `OUT_DIR`.

use std::path::PathBuf;

const SPEC: &str = "../cmux-cloud-client/openapi.json";

fn main() -> Result<(), String> {
    println!("cargo::rerun-if-changed=build.rs");
    println!("cargo::rerun-if-changed={SPEC}");
    let text = std::fs::read_to_string(SPEC).map_err(|e| format!("{SPEC}: {e}"))?;
    let doc: serde_json::Value = serde_json::from_str(&text).map_err(|e| format!("{SPEC}: {e}"))?;
    let dest = PathBuf::from(std::env::var("OUT_DIR").map_err(|e| format!("OUT_DIR: {e}"))?)
        .join("routes.rs");
    std::fs::write(&dest, routes(&doc)?).map_err(|e| format!("write {}: {e}", dest.display()))
}

/// `src/lib.rs`'s functions: one per operation, named like the client's method for it, with the
/// path's placeholders as its arguments.
fn routes(doc: &serde_json::Value) -> Result<String, String> {
    let paths = doc["paths"].as_object().ok_or("the spec has no paths")?;
    let mut code = String::new();
    for (path, operations) in paths {
        let operations = operations.as_object().ok_or_else(|| format!("{path} is no object"))?;
        for (method, operation) in operations {
            let Some(id) = operation["operationId"].as_str() else { continue };
            let (mut template, mut names) = (String::new(), Vec::new());
            for part in path.split('/').skip(1) {
                template.push('/');
                match part.strip_prefix('{').and_then(|p| p.strip_suffix('}')) {
                    Some(name) => {
                        template.push_str("{}");
                        names.push(snake(name));
                    }
                    None => template.push_str(part),
                }
            }
            let arguments: Vec<_> = names.iter().map(|n| format!("{n}: &str")).collect();
            let values: Vec<_> = names.iter().map(|n| format!(", segment({n})")).collect();
            let method = method.to_uppercase();
            let path_code = if names.is_empty() {
                format!("\"{template}\".to_owned()")
            } else {
                format!("format!(\"{template}\"{})", values.concat())
            };
            code.push_str(&format!(
                "/// `{method} {path}`.\npub fn {}({}) -> Route {{\n    Route {{ method: \"{method}\", path: {path_code} }}\n}}\n",
                snake(id),
                arguments.join(", "),
            ));
        }
    }
    Ok(code)
}

fn snake(name: &str) -> String {
    let mut out = String::new();
    for c in name.chars() {
        if !c.is_ascii_alphanumeric() {
            out.push('_');
        } else {
            if c.is_ascii_uppercase() && !out.is_empty() && !out.ends_with('_') {
                out.push('_');
            }
            out.push(c.to_ascii_lowercase());
        }
    }
    out
}
