use super::*;

fn surface<'a>(reply: &'a Value, id: &str) -> &'a Value {
    reply["surfaces"]
        .as_array()
        .and_then(|rows| rows.iter().find(|row| row["id"] == id))
        .unwrap_or_else(|| panic!("describe-api has no {id} section: {reply}"))
}

#[test]
fn every_served_surface_answers_its_range_capabilities_and_registry_digest() {
    let reply = describe_api().unwrap();
    assert_eq!(reply["registry"], "cmux.api-registry/1");
    let registry: Value = serde_json::from_str(&API_REGISTRY.inflate()).unwrap();
    for id in SURFACES {
        let row = surface(&reply, id);
        let (digest, counts) = registry_row(&registry, id);
        assert!(digest.as_str().is_some_and(|d| d.starts_with("fnv1a64:")), "{id}: {row}");
        assert_eq!(row["digest"], digest, "{id}");
        assert_eq!(row["counts"], counts, "{id}");
        assert!(row["version"].as_u64().is_some(), "{id}: version {row}");
        assert!(
            row["min_version"].as_u64().unwrap() <= row["version"].as_u64().unwrap(),
            "{id}: {row}"
        );
        assert!(row["capabilities"].as_array().is_some_and(|c| !c.is_empty()), "{id}: {row}");
    }
}

#[test]
fn the_mux_section_matches_identify() {
    let reply = describe_api().unwrap();
    let mux = surface(&reply, "mux");
    let (revision, min_revision) = crate::server::api_revision_wire::identify_fields();
    assert_eq!(mux["version"], revision);
    assert_eq!(mux["min_version"], min_revision);
    assert_eq!(mux["capabilities"], json!(crate::server::capabilities::always_identified()));
    assert!(
        crate::server::capabilities::always_identified().contains(&API_DESCRIBE_CAPABILITY),
        "identify must advertise {API_DESCRIBE_CAPABILITY}"
    );
}

#[test]
fn the_resource_section_lists_every_catalog_operation() {
    let reply = describe_api().unwrap();
    let v2 = surface(&reply, "resource-api-v2");
    assert_eq!(v2["protocol"], "cmux.protocol/2");
    let ops = v2["capabilities"].as_array().unwrap();
    assert_eq!(Some(ops.len() as u64), v2["counts"]["operations"].as_u64());
    assert!(ops.iter().any(|op| op == "settings.schema"));
}
