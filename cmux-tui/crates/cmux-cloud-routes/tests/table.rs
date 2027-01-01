//! The generated table on routes its callers use.

use cmux_cloud_routes::*;

#[test]
fn a_route_has_the_specs_method_and_path() {
    let link = cloud_previews_create_link("vm_1", "3000");
    assert_eq!(link.method, "POST");
    assert_eq!(link.path, "/v1/cloud/machines/vm_1/previews/3000/links");
    assert_eq!(cloud_previews_grant("vm_1", "3000").method, "PUT");
    assert_eq!(auth_challenge(), Route { method: "POST", path: "/v1/auth/challenge".into() });
}

#[test]
fn a_value_stays_in_its_segment() {
    assert_eq!(machines_get("a/../b?c").path, "/v1/machines/a%2F..%2Fb%3Fc");
}
