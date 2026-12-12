use cmux_embed::minified_json;

static MINIFIED: &str = minified_json!(include_str!("fixtures/pretty.json"));
const PRETTY: &str = include_str!("fixtures/pretty.json");

#[test]
fn drops_only_the_whitespace_between_tokens() {
    assert_eq!(
        MINIFIED,
        r#"{"name":"a catalog\twith  spaces","quoted":"say \"hi\" \\","list":[1,2.5,{"nested":"x y"}],"empty":{}}"#
    );
    let parse = |json: &str| serde_json::from_str::<serde_json::Value>(json).unwrap();
    assert_eq!(parse(MINIFIED), parse(PRETTY));
}
