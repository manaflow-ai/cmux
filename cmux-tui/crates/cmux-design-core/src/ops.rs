//! The JSON op dispatch: `AREA.NAME` goes to that area's `call(NAME, request)`.
//!
//! Each area module owns its own op table, so a new op touches only its module.

use serde_json::Value;

/// Why an op gave no reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpError {
    /// No such op.
    Unknown,
    /// The request is not the JSON the op takes.
    Invalid(String),
}

/// An area's reply.
pub type OpResult = Result<Value, OpError>;

/// Reads a request into the op's typed form.
pub fn parse<T: serde::de::DeserializeOwned>(request: &Value) -> Result<T, OpError> {
    T::deserialize(request).map_err(|e| OpError::Invalid(e.to_string()))
}

/// Writes a typed reply.
pub fn reply<T: serde::Serialize>(value: &T) -> OpResult {
    serde_json::to_value(value).map_err(|e| OpError::Invalid(e.to_string()))
}

/// Runs the op `op` (`AREA.NAME`) on `request`.
pub fn call(op: &str, request: &Value) -> OpResult {
    let Some((area, name)) = op.split_once('.') else {
        return Err(OpError::Unknown);
    };
    match area {
        "app" => crate::app::call(name, request),
        "core" => core(name, request),
        "dialog" => crate::dialog::call(name, request),
        "hover" => crate::hover::call(name, request),
        "launch" => crate::launch::call(name, request),
        "menu" => crate::menu::call(name, request),
        "motion" => crate::motion::call(name, request),
        "overlay" => crate::overlay::call(name, request),
        "status" => crate::tokens::status::call(name, request),
        "popup" => crate::overlay::popup_model::call(name, request),
        "toast" => crate::toast::call(name, request),
        "theme" => crate::theme::call(name, request),
        "tokens" => crate::tokens::call(name, request),
        "wallpaper" => crate::wallpaper::call(name, request),
        "window" => crate::window::call(name, request),
        _ => Err(OpError::Unknown),
    }
}

/// `core.echo`: the request back (the app's link check).
fn core(name: &str, request: &Value) -> OpResult {
    match name {
        "echo" => Ok(request.clone()),
        _ => Err(OpError::Unknown),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn echo_returns_the_request() {
        let request = json!({"a": 1});
        assert_eq!(call("core.echo", &request), Ok(request));
    }

    #[test]
    fn unknown_ops_and_areas_are_unknown() {
        for op in ["", "core", "core.nope", "nope.echo", ".echo"] {
            assert_eq!(call(op, &json!({})), Err(OpError::Unknown), "{op}");
        }
    }

    #[test]
    fn standard_compare_parity_with_chunked_reference() {
        use std::cmp::Ordering;
        enum RefChunk<'a> {
            Digits(&'a str),
            Text(String),
        }
        fn ref_chunks(text: &str) -> Vec<RefChunk<'_>> {
            let mut out = Vec::new();
            let mut start = 0;
            let mut digits: Option<bool> = None;
            for (index, ch) in text.char_indices() {
                let is_digit = ch.is_ascii_digit();
                if let Some(prev) = digits
                    && prev != is_digit
                {
                    let part = &text[start..index];
                    out.push(if prev {
                        RefChunk::Digits(part)
                    } else {
                        RefChunk::Text(part.to_lowercase())
                    });
                    start = index;
                }
                digits = Some(is_digit);
            }
            if let Some(prev) = digits {
                let part = &text[start..];
                out.push(if prev {
                    RefChunk::Digits(part)
                } else {
                    RefChunk::Text(part.to_lowercase())
                });
            }
            out
        }
        fn ref_compare(lhs: &str, rhs: &str) -> Ordering {
            let (left, right) = (ref_chunks(lhs), ref_chunks(rhs));
            for (l, r) in left.iter().zip(right.iter()) {
                let order = match (l, r) {
                    (RefChunk::Digits(a), RefChunk::Digits(b)) => {
                        let (a, b) = (a.trim_start_matches('0'), b.trim_start_matches('0'));
                        a.len().cmp(&b.len()).then_with(|| a.cmp(b))
                    }
                    (RefChunk::Text(a), RefChunk::Text(b)) => a.cmp(b),
                    (RefChunk::Digits(_), RefChunk::Text(_)) => Ordering::Less,
                    (RefChunk::Text(_), RefChunk::Digits(_)) => Ordering::Greater,
                };
                if order != Ordering::Equal {
                    return order;
                }
            }
            left.len().cmp(&right.len()).then_with(|| lhs.cmp(rhs))
        }

        let samples = [
            "",
            "0",
            "00",
            "007",
            "7",
            "07",
            "10",
            "2",
            "a",
            "A",
            "a1",
            "a2",
            "a10",
            "A2",
            "Sonoma 1",
            "Sonoma 2",
            "Sonoma 10",
            "sonoma 02",
            "Ventura Light 12",
            "Ventura Dark 3",
            "Café 2",
            "café 10",
            "İstanbul 1",
            "istanbul 2",
            "123abc456",
            "123ABC0456",
        ];
        for lhs in samples {
            for rhs in samples {
                assert_eq!(
                    crate::wallpaper::catalog::apple::standard_compare(lhs, rhs),
                    ref_compare(lhs, rhs),
                    "mismatch for ({lhs:?}, {rhs:?})"
                );
            }
        }
    }

    #[test]
    fn audit_dynamic_and_tint_fast_path_parity() {
        use crate::tokens::status::plan::Tint;
        use crate::tokens::themes::audit::{
            PlaygroundEntry, name_matches, playground_shown, playground_sorted,
        };
        use crate::wallpaper::dynamic::{Motion, StoreChoice, read_store};

        for tint in Tint::ALL {
            let serde_key = serde_json::to_value(tint).unwrap();
            assert_eq!(serde_key.as_str(), Some(tint.as_str()));
        }

        let pairs = [
            ("Solarized Dark", "dark"),
            ("Solarized Dark", "SOLAR"),
            ("Solarized Dark", ""),
            ("Solarized Dark", "light"),
            ("Café Noir", "café"),
            ("Café Noir", "NOIR"),
            ("Catppuccin Mocha", "MOCHA"),
        ];
        for (name, query) in pairs {
            assert_eq!(
                name_matches(name, query),
                name.to_lowercase().contains(&query.to_lowercase()),
                "name_matches({name:?}, {query:?})"
            );
        }

        let entries = vec![
            PlaygroundEntry { name: "Zulu".into(), is_dark: true, samples: vec![] },
            PlaygroundEntry { name: "Alpha Dark".into(), is_dark: true, samples: vec![] },
            PlaygroundEntry { name: "Beta".into(), is_dark: false, samples: vec![] },
        ];
        assert_eq!(playground_shown(&entries, "DARK", false), vec![1]);
        let sorted = playground_sorted(entries);
        let names: Vec<&str> = sorted.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, vec!["Alpha Dark", "Beta", "Zulu"]);

        let choice = StoreChoice {
            provider: Some("com.apple.wallpaper.choice.Aerial".into()),
            strings: vec!["abc-123".into(), "Time-Of-Day".into(), "nope_id".into()],
        };
        assert!(choice.is_aerial());
        assert_eq!(choice.aerial_ids(), vec!["abc-123".to_string(), "Time-Of-Day".to_string()]);
        assert_eq!(choice.motion(), Some(Motion::Time));

        let store = json!({
            "Displays": {
                "DISPLAY-UUID-1": {
                    "Desktop": {
                        "Content": {
                            "Choices": [{"Provider": "com.apple.Aerial", "b": "DARK", "a": "id-1"}]
                        }
                    }
                }
            }
        });
        let found = read_store(&store, Some("display-uuid-1")).unwrap();
        assert!(found.is_aerial());
        assert_eq!(found.motion(), Some(Motion::Dark));
    }
}
