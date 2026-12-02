use super::*;

fn section<'a>(reply: &'a Value, id: &str) -> &'a Value {
    reply["surfaces"]
        .as_array()
        .and_then(|rows| rows.iter().find(|row| row["id"] == id))
        .unwrap_or_else(|| panic!("api-list has no {id} section: {reply}"))
}

fn names(rows: &Value) -> Vec<&str> {
    rows.as_array().unwrap().iter().map(|row| row["name"].as_str().unwrap()).collect()
}

#[test]
fn api_list_is_describe_api_plus_every_method_and_event() {
    let list = api_list().unwrap();
    let describe = super::super::describe_api::describe_api().unwrap();
    assert_eq!(list["envelope"], API_ENVELOPE);
    assert_eq!(list["registry"], describe["registry"]);
    for id in super::super::describe_api::SURFACES {
        let (listed, described) = (section(&list, id), section(&describe, id));
        for key in described.as_object().unwrap().keys() {
            assert_eq!(listed[key], described[key], "{id}.{key}");
        }
    }
    let mux = section(&list, "mux");
    let methods = names(&mux["methods"]);
    let events = names(&mux["events"]);
    assert_eq!(Some(methods.len() as u64), mux["counts"]["commands"].as_u64());
    assert_eq!(Some(events.len() as u64), mux["counts"]["events"].as_u64());
    assert!(methods.is_sorted() && events.is_sorted());
    for name in ["identify", "describe-api", "api-list", "api-llms"] {
        assert!(methods.contains(&name), "mux methods lack {name}");
    }
    let v2 = section(&list, "resource-api-v2");
    let ops = names(&v2["methods"]);
    assert_eq!(Some(ops.len() as u64), v2["counts"]["operations"].as_u64());
    assert_eq!(v2["capabilities"], json!(ops));
}

#[test]
fn mux_rows_carry_the_schema_gate() {
    let list = api_list().unwrap();
    let mux = section(&list, "mux");
    let row = |name: &str| {
        mux["methods"].as_array().unwrap().iter().find(|row| row["name"] == name).unwrap().clone()
    };
    assert_eq!(
        row("api-list"),
        json!({"name": "api-list", "since": 12, "capability": API_LIST_CAPABILITY,
               "authority": "control", "stream": null})
    );
    assert_eq!(row("describe-api")["capability"], "api-describe-v1");
}

#[test]
fn identify_advertises_api_list() {
    assert!(
        crate::server::capabilities::always_identified().contains(&API_LIST_CAPABILITY),
        "identify must advertise {API_LIST_CAPABILITY}"
    );
}

#[test]
fn api_llms_names_every_method_and_operation() {
    let reply = api_llms().unwrap();
    assert_eq!(reply["envelope"], API_ENVELOPE);
    assert_eq!(reply["format"], "text/markdown");
    let text = reply["text"].as_str().unwrap();
    let list = api_list().unwrap();
    for id in super::super::describe_api::SURFACES {
        let section = section(&list, id);
        assert!(text.contains(section["digest"].as_str().unwrap()), "{id} digest");
        for name in names(&section["methods"]) {
            assert!(text.contains(&format!("- `{name}`")), "api-llms lacks {id} {name}");
        }
    }
    assert!(text.contains("- `list-workspaces` {"), "request fields are listed");
    // Bounded: one short line per method, event and operation.
    assert!(text.len() < 256 * 1024, "api-llms is {} bytes", text.len());
}

#[test]
fn clipped_cuts_on_a_char_boundary() {
    assert_eq!(clipped("a  b\nc", 10), "a b c");
    assert_eq!(clipped("ééé", 3), "é...");
}
