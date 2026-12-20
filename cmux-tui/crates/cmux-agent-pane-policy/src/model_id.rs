//! Pure-std model id validation shared by `params::is_model_id` and lean callers.

/// The longest `_meta.acpmux.model` a start may carry, in bytes.
pub const MAXIMUM_MODEL_ID_BYTES: usize = 256;

/// One plain model id as harnesses name them (`claude-opus-5-5[1m]`,
/// `provider/model:tag`, `model@version`): 1 to [`MAXIMUM_MODEL_ID_BYTES`]
/// ASCII letters, digits and `._-/:@[]+`, not starting with `-`
/// (AcpmuxPaneMethods+Params.swift `isModelID`).
fn is_plain_model_id(model: &str) -> bool {
    !model.is_empty()
        && model.len() <= MAXIMUM_MODEL_ID_BYTES
        && !model.starts_with('-')
        && model.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-/:@[]+".contains(&b))
}

/// DSH exposes a compact JSON pair as its opaque ACP model id. Preserve the exact
/// spelling for model selection. A switch on an existing session may omit the
/// harness, so recognize only DSH's account and API providers in that case.
pub fn is_model_id(model: &str, harness: Option<&str>) -> bool {
    if is_plain_model_id(model) {
        return true;
    }
    if model.len() > MAXIMUM_MODEL_ID_BYTES || harness.is_some_and(|id| id != "deepseek") {
        return false;
    }
    let Some(inner) = model.strip_prefix(r#"[""#).and_then(|s| s.strip_suffix(r#""]"#)) else {
        return false;
    };
    let Some((provider, id)) = inner.split_once(r#"",""#) else {
        return false;
    };
    matches!(provider, "deepseek-account" | "deepseek-official") && is_plain_model_id(id)
}
