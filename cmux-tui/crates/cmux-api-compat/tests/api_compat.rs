//! Behavior tests for cmux-api-compat. Every test name contains `api_compat`
//! so `scripts/ci/cmux-tui-focused-test.sh api_compat` selects them.

mod api_compat {
    use std::sync::Arc;

    use cmux_api_compat::handshake::{RevisionHello, Translator, negotiate};
    use cmux_api_compat::{Change, Compat, Conversion, Direction, MessageChange, Schema};
    use serde_json::{Value, json};

    const KIND: &str = "event:workspace";

    fn mc(change: Change) -> MessageChange {
        MessageChange { message: KIND.into(), change }
    }

    fn compat(revisions: Vec<Vec<Change>>) -> Compat {
        let mut schema = Schema::new("test", 1);
        for changes in revisions {
            schema.push("", changes.into_iter().map(mc).collect());
        }
        Compat::new(schema).unwrap()
    }

    fn tr(c: &Compat, from: u32, to: u32, input: &str) -> String {
        String::from_utf8(c.translate(KIND, from, to, input.as_bytes()).unwrap().into_owned())
            .unwrap()
    }

    fn rename(path: &str, to: &str) -> Change {
        Change::Rename { path: path.into(), to: to.into() }
    }

    #[test]
    fn api_compat_rename_upgrades_and_downgrades() {
        let c = compat(vec![vec![rename("/ws/*/name", "title")]]);
        let old = r#"{"ws":[{"name":"a","id":1},{"id":2}]}"#;
        let new = r#"{"ws":[{"title":"a","id":1},{"id":2}]}"#;
        assert_eq!(tr(&c, 1, 2, old), new);
        assert_eq!(tr(&c, 2, 1, new), old);
    }

    #[test]
    fn api_compat_add_and_remove_use_defaults_in_the_right_direction() {
        let c = compat(vec![
            vec![Change::Add { path: "/opts/zoom".into(), default: json!(1) }],
            vec![Change::Remove { path: "/legacy".into(), default: json!("x") }],
        ]);
        // Old client (rev 1) -> new server (rev 3): zoom filled in, legacy dropped.
        assert_eq!(tr(&c, 1, 3, r#"{"opts":{},"legacy":"y"}"#), r#"{"opts":{"zoom":1}}"#);
        // A present member keeps its value.
        assert_eq!(tr(&c, 1, 3, r#"{"opts":{"zoom":2}}"#), r#"{"opts":{"zoom":2}}"#);
        // New server -> old client: zoom removed, legacy restored with its default.
        assert_eq!(tr(&c, 3, 1, r#"{"opts":{"zoom":2}}"#), r#"{"opts":{},"legacy":"x"}"#);
    }

    /// Fleet proptest find (5f9ba6b): a rename onto a key the input already
    /// has emitted that key twice. A rename replaces its target.
    #[test]
    fn api_compat_rename_onto_an_existing_key_replaces_it() {
        let c = compat(vec![
            vec![Change::Remove { path: "/a".into(), default: json!(0) }],
            vec![Change::Move { from: "/a".into(), path: "/r1".into() }],
        ]);
        assert_eq!(tr(&c, 3, 1, r#"{"a":null}"#), r#"{"a":0}"#);
        let c = compat(vec![vec![rename("/a", "b")]]);
        assert_eq!(tr(&c, 1, 2, r#"{"b":1,"a":2}"#), r#"{"b":2}"#);
        assert_eq!(tr(&c, 1, 2, r#"{"b":1}"#), r#"{}"#);
    }

    /// Fleet proptest find (ba8b81c): a move creates the missing parents of
    /// its destination, so a later rule under that parent runs after it.
    #[test]
    fn api_compat_add_under_a_parent_a_move_created() {
        let c = compat(vec![
            vec![Change::Move { from: "/e".into(), path: "/c/r0".into() }],
            vec![Change::Add { path: "/c/r1".into(), default: json!(1) }],
        ]);
        let up: Value = serde_json::from_str(&tr(&c, 1, 3, r#"{"e":null}"#)).unwrap();
        assert_eq!(up, json!({"c": {"r0": null, "r1": 1}}));
    }

    #[test]
    fn api_compat_move_across_parents_round_trips() {
        let c =
            compat(vec![vec![Change::Move { from: "/cwd".into(), path: "/location/cwd".into() }]]);
        let up: Value = serde_json::from_str(&tr(&c, 1, 2, r#"{"cwd":"/tmp","id":3}"#)).unwrap();
        assert_eq!(up, json!({"location": {"cwd": "/tmp"}, "id": 3}));
        let down: Value =
            serde_json::from_str(&tr(&c, 2, 1, r#"{"location":{"cwd":"/tmp"},"id":3}"#)).unwrap();
        assert_eq!(down, json!({"location": {}, "cwd": "/tmp", "id": 3}));
    }

    #[test]
    fn api_compat_retype_and_rename_value() {
        let c = compat(vec![
            vec![Change::Retype {
                path: "/ws/*/unread".into(),
                up: Conversion::NumberToString,
                down: Conversion::StringToNumber,
            }],
            vec![Change::RenameValue {
                path: "/ws/*/state".into(),
                from: json!("idle"),
                to: json!("ready"),
            }],
        ]);
        assert_eq!(
            tr(&c, 1, 3, r#"{"ws":[{"unread":3,"state":"idle"},{"unread":0,"state":"busy"}]}"#),
            r#"{"ws":[{"unread":"3","state":"ready"},{"unread":"0","state":"busy"}]}"#
        );
        assert_eq!(
            tr(&c, 3, 1, r#"{"ws":[{"unread":"3","state":"ready"}]}"#),
            r#"{"ws":[{"unread":3,"state":"idle"}]}"#
        );
    }

    #[test]
    fn api_compat_fill_acts_only_in_its_direction() {
        let c = compat(vec![vec![Change::Fill {
            path: "/title".into(),
            default: json!(""),
            direction: Direction::Down,
        }]]);
        assert_eq!(tr(&c, 1, 2, "{}"), "{}");
        assert_eq!(tr(&c, 2, 1, "{}"), r#"{"title":""}"#);
    }

    #[test]
    fn api_compat_untouched_values_are_copied_byte_for_byte() {
        let c = compat(vec![vec![rename("/a/name", "title")]]);
        // Odd spacing, number forms and escapes outside the rule path survive as written.
        let input = "{ \"big\" : [1.0e10, -0.0, \"\\u00e9\\n\"] , \"a\" : {\"name\" : 1 , \"x\" : { \"y\" : 2 }}}\n";
        let out = tr(&c, 1, 2, input);
        assert_eq!(
            out,
            "{\"big\":[1.0e10, -0.0, \"\\u00e9\\n\"],\"a\":{\"title\":1,\"x\":{ \"y\" : 2 }}}\n"
        );
    }

    #[test]
    fn api_compat_escaped_keys_match_their_rule() {
        let c = compat(vec![vec![rename("/a~1b", "c")]]);
        assert_eq!(tr(&c, 1, 2, r#"{"a\/b":1}"#), r#"{"c":1}"#);
    }

    #[test]
    fn api_compat_identity_chain_borrows_the_input() {
        let c = compat(vec![vec![]]);
        let input = br#"{"a":1}"#;
        assert!(matches!(c.translate(KIND, 1, 2, input).unwrap(), std::borrow::Cow::Borrowed(_)));
        assert!(matches!(
            c.translate("event:other", 1, 2, input).unwrap(),
            std::borrow::Cow::Borrowed(_)
        ));
    }

    #[test]
    fn api_compat_malformed_input_on_a_rule_path_is_an_error() {
        let c = compat(vec![vec![rename("/a/name", "title")]]);
        assert!(c.translate(KIND, 1, 2, br#"{"a":{"name":1"#).is_err());
        assert!(c.translate(KIND, 1, 2, br#"{"a":1} trailing"#).is_err());
    }

    #[test]
    fn api_compat_programs_are_cached_and_equal_chains_interned() {
        // Revision 3 does not touch KIND, so 1->2 and 1->3 are the same chain.
        let mut schema = Schema::new("test", 1);
        schema.push("", vec![mc(rename("/a", "b"))]);
        schema.push(
            "",
            vec![MessageChange { message: "event:other".into(), change: rename("/x", "y") }],
        );
        let c = Compat::new(schema).unwrap();
        let p12 = c.program(KIND, 1, 2).unwrap();
        let p13 = c.program(KIND, 1, 3).unwrap();
        assert!(Arc::ptr_eq(&p12, &p13));
        assert!(Arc::ptr_eq(&p12, &c.program(KIND, 1, 2).unwrap()));
        assert!(!Arc::ptr_eq(&p12, &c.program(KIND, 2, 1).unwrap()));
    }

    #[test]
    fn api_compat_broadcast_translates_once_per_distinct_chain() {
        let c = compat(vec![vec![rename("/a", "b")], vec![], vec![rename("/b", "c")]]);
        // Message written at rev 4; peers at revs 1, 2, 3 and 4.
        let mut broadcast = c.broadcast(KIND, 4, br#"{"c":1}"#);
        let mut outputs = Vec::new();
        for i in 0..100u32 {
            outputs.push(broadcast.for_peer(1 + i % 4).unwrap());
        }
        // rev 2 and rev 3 share a chain; rev 4 is identity: 2 rewrites in total.
        assert_eq!(broadcast.translations(), 2);
        assert_eq!(&*outputs[0], br#"{"a":1}"#);
        assert_eq!(&*outputs[1], br#"{"b":1}"#);
        assert_eq!(&*outputs[2], br#"{"b":1}"#);
        assert_eq!(&*outputs[3], br#"{"c":1}"#);
    }

    #[test]
    fn api_compat_ten_thousand_rename_chain_collapses_to_one_member() {
        let mut changes = vec![vec![rename("/w/*/name", "n1")]];
        for k in 2..=10_000 {
            changes.push(vec![rename(&format!("/w/*/n{}", k - 1), &format!("n{k}"))]);
        }
        let c = compat(changes);
        let program = c.program(KIND, 1, 10_001).unwrap();
        assert!(program.trie_size() <= 4, "trie has {} nodes", program.trie_size());
        assert_eq!(tr(&c, 1, 10_001, r#"{"w":[{"name":1}]}"#), r#"{"w":[{"n10000":1}]}"#);
        assert_eq!(tr(&c, 10_001, 1, r#"{"w":[{"n10000":1}]}"#), r#"{"w":[{"name":1}]}"#);
    }

    #[test]
    fn api_compat_out_of_range_revisions_are_refused() {
        let c = compat(vec![vec![rename("/a", "b")]]);
        assert!(c.translate(KIND, 1, 3, b"{}").is_err());
        assert!(c.translate(KIND, 0, 2, b"{}").is_err());
    }

    #[test]
    fn api_compat_schema_round_trips_through_json() {
        let text = r#"{"protocol":"cmux-mux","base":12,"revisions":[{"rev":13,"note":"n","changes":[
            {"message":"event:bell","op":"rename","path":"/surface","to":"tab"},
            {"message":"request:ping","op":"retype","path":"/n","up":{"kind":"number_to_string"},"down":{"kind":"string_to_number"}},
            {"message":"request:ping","op":"fill","path":"/m","default":0,"direction":"up"}]}]}"#;
        let schema = Schema::from_json(text.as_bytes()).unwrap();
        assert_eq!(schema.current(), 13);
        assert!(
            Schema::from_json(br#"{"protocol":"p","base":1,"revisions":[{"rev":3}]}"#).is_err()
        );
        assert!(Schema::from_json(br#"{"protocol":"p","base":1,"revisions":[{"rev":2,"changes":[{"message":"m","op":"rename","path":"","to":"x"}]}]}"#).is_err());
    }

    #[test]
    fn api_compat_handshake_picks_the_newer_side() {
        let hello =
            |api_revision, min_api_revision| RevisionHello { api_revision, min_api_revision };
        let n = negotiate(hello(14, 12), Some(hello(12, 12)), 12).unwrap();
        assert_eq!(n.translator, Translator::Us);
        let n = negotiate(hello(12, 12), Some(hello(14, 12)), 12).unwrap();
        assert_eq!(n.translator, Translator::Peer);
        assert_eq!(negotiate(hello(13, 12), None, 12).unwrap().peer, 12);
        assert_eq!(
            negotiate(hello(13, 12), Some(hello(13, 13)), 12).unwrap().translator,
            Translator::Nobody
        );
        assert!(negotiate(hello(20, 15), Some(hello(12, 12)), 12).is_err());

        // End to end: old client, new server; the server translates both ways.
        let c = compat(vec![vec![rename("/name", "title")]]);
        let n = negotiate(RevisionHello::ours(&c), Some(hello(1, 1)), 1).unwrap();
        assert_eq!(&*n.outgoing(&c, KIND, br#"{"title":"x"}"#).unwrap(), br#"{"name":"x"}"#);
        assert_eq!(&*n.incoming(&c, KIND, br#"{"name":"x"}"#).unwrap(), br#"{"title":"x"}"#);
    }

    mod coverage {
        use cmux_api_compat::coverage::{
            Snapshot, Verdict, breaking_changes, check, surface_from_sdk_schema,
        };
        use cmux_api_compat::{Change, MessageChange, Schema};
        use serde_json::{Value, json};

        fn sdk(fields: Value, event_fields: Value) -> Value {
            json!({
                "types": {"Id": {"kind": "alias", "target": {"kind": "scalar", "name": "uint64"}},
                          "State": {"kind": "enum", "values": ["idle", "busy"]}},
                "commands": {"rename-tab": {"request": {"kind": "object", "fields": fields},
                                            "result": {"kind": "object", "fields": {}}}},
                "events": {"tab": {"payload": {"kind": "object", "fields": event_fields}}}
            })
        }

        fn field(ty: Value, required: bool) -> Value {
            json!({"type": ty, "presence": if required {"required"} else {"optional"}, "nullable": false})
        }

        fn base() -> Value {
            sdk(
                json!({"tab": field(json!({"kind": "ref", "name": "Id"}), true),
                       "title": field(json!({"kind": "scalar", "name": "string"}), false)}),
                json!({"tab": field(json!({"kind": "ref", "name": "Id"}), true),
                       "state": field(json!({"kind": "ref", "name": "State"}), true)}),
            )
        }

        #[test]
        fn api_compat_coverage_flattens_requests_and_events() {
            let surface = surface_from_sdk_schema(&base());
            assert_eq!(surface["request:rename-tab"]["/tab"].ty, "uint64");
            assert!(surface["request:rename-tab"]["/tab"].required);
            assert_eq!(surface["event:tab"]["/state"].values.len(), 2);
        }

        #[test]
        fn api_compat_coverage_additive_changes_are_not_breaks() {
            let old = surface_from_sdk_schema(&base());
            let mut new_sdk = base();
            new_sdk["commands"]["rename-tab"]["request"]["fields"]["color"] =
                field(json!({"kind": "scalar", "name": "string"}), false);
            new_sdk["events"]["tab"]["payload"]["fields"]["pinned"] =
                field(json!({"kind": "scalar", "name": "bool"}), true);
            assert!(breaking_changes(&old, &surface_from_sdk_schema(&new_sdk)).is_empty());
        }

        #[test]
        fn api_compat_coverage_typing_server_opaque_json_is_not_a_break() {
            let json_field = field(json!({"kind": "opaque_json"}), true);
            let old_sdk = sdk(json!({"blob": json_field}), json!({"blob": json_field}));
            let old = surface_from_sdk_schema(&old_sdk);
            let mut new_sdk = old_sdk;
            let typed = field(
                json!({"kind": "array", "items": {"kind": "scalar", "name": "string"}}),
                true,
            );
            new_sdk["events"]["tab"]["payload"]["fields"]["blob"] = typed.clone();
            new_sdk["commands"]["rename-tab"]["request"]["fields"]["blob"] = typed;
            let breaks = breaking_changes(&old, &surface_from_sdk_schema(&new_sdk));
            let paths: Vec<_> =
                breaks.iter().map(|b| format!("{} {}", b.message, b.path)).collect();
            assert_eq!(paths, vec!["request:rename-tab /blob"], "{breaks:?}");
        }

        #[test]
        fn api_compat_coverage_breaks_need_rules() {
            let old = surface_from_sdk_schema(&base());
            let mut new_sdk = base();
            let fields = new_sdk["events"]["tab"]["payload"]["fields"].as_object_mut().unwrap();
            let tab = fields.remove("tab").unwrap();
            fields.insert("surface".into(), tab);
            new_sdk["types"]["State"]["values"] = json!(["idle", "busy", "done"]);
            new_sdk["commands"]["rename-tab"]["request"]["fields"]["title"]["presence"] =
                json!("required");
            let new = surface_from_sdk_schema(&new_sdk);
            let breaks = breaking_changes(&old, &new);
            let paths: Vec<_> =
                breaks.iter().map(|b| format!("{} {}", b.message, b.path)).collect();
            assert_eq!(
                paths,
                vec!["event:tab /state", "event:tab /tab", "request:rename-tab /title"],
                "{breaks:?}"
            );

            let snapshot = Snapshot { revision: 12, surface: old };
            let mut schema = Schema::new("cmux-mux", 12);
            assert!(
                matches!(check(&snapshot, &new, &schema), Verdict::Uncovered(m) if m.len() == 3)
            );
            schema.push(
                "tab is surface; done state; title required",
                vec![
                    MessageChange {
                        message: "event:tab".into(),
                        change: Change::Rename { path: "/tab".into(), to: "surface".into() },
                    },
                    MessageChange {
                        message: "event:tab".into(),
                        change: Change::RenameValue {
                            path: "/state".into(),
                            from: json!("busy"),
                            to: json!("done"),
                        },
                    },
                    MessageChange {
                        message: "request:rename-tab".into(),
                        change: Change::Fill {
                            path: "/title".into(),
                            default: json!(""),
                            direction: cmux_api_compat::Direction::Up,
                        },
                    },
                ],
            );
            assert!(matches!(check(&snapshot, &new, &schema), Verdict::StaleSnapshot { .. }));
            let fresh = Snapshot { revision: 13, surface: new.clone() };
            assert_eq!(check(&fresh, &new, &schema), Verdict::Clean);
        }

        #[test]
        fn api_compat_coverage_real_daemon_schema_matches_snapshot() {
            let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../spec");
            let sdk: Value =
                serde_json::from_slice(&std::fs::read(root.join("sdk-schema.json")).unwrap())
                    .unwrap();
            let schema =
                Schema::from_json(&std::fs::read(root.join("api-compat.json")).unwrap()).unwrap();
            let snapshot: Snapshot = serde_json::from_slice(
                &std::fs::read(root.join("api-compat.surface.json")).unwrap(),
            )
            .unwrap();
            let surface = surface_from_sdk_schema(&sdk);
            assert!(surface.len() > 300, "flattened {} message kinds", surface.len());
            assert_eq!(
                check(&snapshot, &surface, &schema),
                Verdict::Clean,
                "run api-compat-check --write"
            );
        }
    }

    mod fixtures {
        use cmux_api_compat::fixtures::{Case, Fixtures, check_fixtures};
        use cmux_api_compat::{Change, MessageChange, Schema};
        use serde_json::json;

        fn schema() -> Schema {
            let mut schema = Schema::new("cmux-mux", 12);
            schema.push(
                "tab is surface",
                vec![MessageChange {
                    message: "event:tab".into(),
                    change: Change::Rename { path: "/tab".into(), to: "surface".into() },
                }],
            );
            schema
        }

        fn case(from: u32, to: u32, input: serde_json::Value, output: serde_json::Value) -> Case {
            Case { message: "event:tab".into(), from, to, input, output }
        }

        #[test]
        fn api_compat_fixtures_every_rule_needs_both_directions() {
            let up = case(12, 13, json!({"tab": 1}), json!({"surface": 1}));
            let down = case(13, 12, json!({"surface": 1}), json!({"tab": 1}));
            let only_up = Fixtures { cases: vec![up.clone()] };
            let problems = check_fixtures(&schema(), &only_up);
            assert_eq!(problems.len(), 1, "{problems:?}");
            assert!(problems[0].contains("downgrade"), "{problems:?}");
            assert!(check_fixtures(&schema(), &Fixtures { cases: vec![up, down] }).is_empty());
        }

        #[test]
        fn api_compat_fixtures_wrong_output_is_reported() {
            let wrong = Fixtures {
                cases: vec![
                    case(12, 13, json!({"tab": 1}), json!({"tab": 1})),
                    case(13, 12, json!({"surface": 1}), json!({"tab": 1})),
                ],
            };
            let problems = check_fixtures(&schema(), &wrong);
            assert_eq!(problems.len(), 1, "{problems:?}");
            assert!(problems[0].starts_with("case 0"), "{problems:?}");
        }

        #[test]
        fn api_compat_fixtures_real_spec_files_agree() {
            let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../spec");
            let schema =
                Schema::from_json(&std::fs::read(root.join("api-compat.json")).unwrap()).unwrap();
            let fixtures: Fixtures = serde_json::from_slice(
                &std::fs::read(root.join("api-compat-fixtures.json")).unwrap(),
            )
            .unwrap();
            assert_eq!(check_fixtures(&schema, &fixtures), Vec::<String>::new());
        }
    }

    mod properties {
        use cmux_api_compat::{Change, Compat, Conversion, Direction, MessageChange, Schema};
        use proptest::prelude::*;
        use serde_json::{Map, Value, json};

        const KEYS: [&str; 5] = ["a", "b", "c", "d", "e"];

        fn doc() -> impl Strategy<Value = Value> {
            let leaf = prop_oneof![
                Just(Value::Null),
                any::<bool>().prop_map(Value::Bool),
                (-50i64..50).prop_map(Value::from),
                "[a-z0-9]{0,3}".prop_map(Value::String),
                Just(json!("12")),
            ];
            leaf.prop_recursive(4, 40, 5, |inner| {
                prop_oneof![
                    prop::collection::vec(inner.clone(), 0..4).prop_map(Value::Array),
                    prop::collection::vec((0..KEYS.len(), inner), 0..5).prop_map(|members| {
                        let mut map = Map::new();
                        for (k, v) in members {
                            map.insert(KEYS[k].to_owned(), v);
                        }
                        Value::Object(map)
                    }),
                ]
            })
        }

        /// A token: a schema key, a wildcard, or a name made by an earlier rule.
        fn token(seed: u32, fresh_so_far: u32) -> String {
            match seed % 8 {
                0 | 1 => "*".to_owned(),
                2 if fresh_so_far > 0 => format!("r{}", seed % fresh_so_far),
                _ => KEYS[(seed as usize / 8) % KEYS.len()].to_owned(),
            }
        }

        fn path(seeds: &[u32], fresh_so_far: u32, last_not_wild: bool) -> String {
            let mut out = String::new();
            for (i, seed) in seeds.iter().enumerate() {
                let mut t = token(*seed, fresh_so_far);
                if last_not_wild && i == seeds.len() - 1 && t == "*" {
                    t = KEYS[*seed as usize % KEYS.len()].to_owned();
                }
                out.push('/');
                out.push_str(&t);
            }
            out
        }

        fn conversion(seed: u32) -> (Conversion, Conversion) {
            match seed % 5 {
                0 => (Conversion::NumberToString, Conversion::StringToNumber),
                1 => (Conversion::Wrap, Conversion::Unwrap),
                2 => (Conversion::Nest { key: "v".into() }, Conversion::Unnest { key: "v".into() }),
                3 => (Conversion::BoolToNumber, Conversion::NumberToBool),
                _ => (Conversion::StringToNumber, Conversion::NumberToString),
            }
        }

        /// One rule; renames and moves always target a fresh name `r<n>`.
        fn make_change(kind: u32, seeds: &[u32], n: u32, all_kinds: bool) -> Change {
            let depth = (seeds[0] % 3 + 1) as usize;
            let p = |last_not_wild| path(&seeds[1..=depth], n, last_not_wild);
            let fresh = format!("r{n}");
            match kind % if all_kinds { 7 } else { 4 } {
                0 => Change::Rename { path: p(true), to: fresh },
                1 => Change::Add {
                    path: format!("{}/{fresh}", path(&seeds[1..depth], n, false)),
                    default: json!(n),
                },
                2 => Change::RenameValue {
                    path: p(false),
                    from: json!(seeds[5] as i64 % 50 - 25),
                    to: json!(format!("~v{n}")),
                },
                3 => {
                    let (up, down) = conversion(seeds[6]);
                    // Wrap/Unwrap and Nest/Unnest invert exactly; the scalar pairs only on matching types.
                    let (up, down) = if matches!(up, Conversion::Wrap | Conversion::Nest { .. }) {
                        (up, down)
                    } else {
                        (Conversion::Wrap, Conversion::Unwrap)
                    };
                    Change::Retype { path: p(false), up, down }
                }
                4 => Change::Remove { path: p(true), default: json!(n) },
                5 => {
                    let (up, down) = conversion(seeds[6]);
                    Change::Retype { path: p(false), up, down }
                }
                _ => {
                    let from = p(true);
                    let mut tokens: Vec<String> =
                        from.split('/').skip(1).map(str::to_owned).collect();
                    let keep = (seeds[7] as usize) % tokens.len();
                    tokens.truncate(keep);
                    let extra = seeds[8] % 2;
                    let mut to = String::new();
                    for t in &tokens {
                        to.push('/');
                        to.push_str(t);
                    }
                    if extra == 1 {
                        to.push_str(&format!("/{}", KEYS[seeds[9] as usize % KEYS.len()]));
                    }
                    to.push_str(&format!("/{fresh}"));
                    // Wildcards must sit in the shared prefix; fall back to a rename otherwise.
                    let shared = tokens.len();
                    let from_tokens: Vec<&str> = from.split('/').skip(1).collect();
                    let nested = to.starts_with(&format!("{from}/"));
                    if nested || from_tokens[shared..].contains(&"*") {
                        Change::Rename { path: from, to: format!("r{n}") }
                    } else {
                        Change::Move { from, path: to }
                    }
                }
            }
        }

        fn chain(all_kinds: bool) -> impl Strategy<Value = Vec<Change>> {
            prop::collection::vec((any::<u32>(), prop::collection::vec(0u32..1000, 10)), 1..25)
                .prop_map(move |rules| {
                    rules
                        .into_iter()
                        .enumerate()
                        .map(|(n, (kind, seeds))| make_change(kind, &seeds, n as u32, all_kinds))
                        .collect()
                })
        }

        fn build(changes: &[Change]) -> Compat {
            let mut schema = Schema::new("prop", 0);
            for change in changes {
                schema
                    .push("", vec![MessageChange { message: "m".into(), change: change.clone() }]);
            }
            Compat::new(schema).expect("generated changes are valid")
        }

        proptest! {
            #![proptest_config(ProptestConfig { cases: 2000, ..ProptestConfig::default() })]

            /// The streaming rewrite equals applying the chain rule by rule,
            /// in both directions, for compact and pretty-printed input.
            #[test]
            fn api_compat_streaming_matches_reference(doc in doc(), changes in chain(true), split in 0usize..30) {
                let compat = build(&changes);
                let top = compat.current();
                let cut = (split as u32).min(top);
                for (from, to) in [(0, top), (top, 0), (cut, top), (top, cut), (0, cut)] {
                    let program = compat.program("m", from, to).unwrap();
                    let mut expected = doc.clone();
                    program.apply_reference(&mut expected);
                    for bytes in [serde_json::to_vec(&doc).unwrap(), serde_json::to_vec_pretty(&doc).unwrap()] {
                        let out = program.rewrite(&bytes).unwrap();
                        let got: Value = serde_json::from_slice(&out).unwrap();
                        prop_assert_eq!(&got, &expected, "from {} to {} changes {:?}", from, to, changes);
                    }
                }
            }

            /// Upgrading then downgrading returns the original document for
            /// exactly invertible chains (renames, adds of new members,
            /// enum renames to new values, wrap/nest retypes).
            #[test]
            fn api_compat_upgrade_then_downgrade_round_trips(doc in doc(), changes in chain(false)) {
                let compat = build(&changes);
                let top = compat.current();
                let bytes = serde_json::to_vec(&doc).unwrap();
                let up = compat.translate("m", 0, top, &bytes).unwrap().into_owned();
                let down = compat.translate("m", top, 0, &up).unwrap();
                let got: Value = serde_json::from_slice(&down).unwrap();
                prop_assert_eq!(got, doc, "changes {:?}", changes);
            }

            /// Arbitrary bytes never panic the editor.
            #[test]
            fn api_compat_garbage_never_panics(bytes in prop::collection::vec(any::<u8>(), 0..200), changes in chain(true)) {
                let compat = build(&changes);
                let _ = compat.translate("m", 0, compat.current(), &bytes);
                let _ = compat.translate("m", compat.current(), 0, &bytes);
            }
        }

        #[test]
        fn api_compat_fill_direction_is_respected_in_chains() {
            let compat = build(&[Change::Fill {
                path: "/a".into(),
                default: json!(1),
                direction: Direction::Up,
            }]);
            assert_eq!(&*compat.translate("m", 0, 1, b"{}").unwrap(), br#"{"a":1}"#);
            assert_eq!(&*compat.translate("m", 1, 0, b"{}").unwrap(), b"{}");
        }
    }

    mod optimization_parity {
        use cmux_api_compat::version::ApiDate;
        use cmux_api_compat::{Change, Compat, Conversion, Direction, MessageChange, Schema};
        use serde_json::{Map, Value, json};

        fn fnv1a_64(bytes: &[u8]) -> u64 {
            let mut h: u64 = 0xcbf2_9ce4_8422_2325;
            for &b in bytes {
                h ^= u64::from(b);
                h = h.wrapping_mul(0x0100_0000_01b3);
            }
            h
        }

        fn canonical_hash(v: &Value) -> u64 {
            fnv1a_64(&serde_json::to_vec(v).unwrap())
        }

        fn build_schema(changes: Vec<Change>) -> Compat {
            let mut schema = Schema::new("parity", 0);
            for c in changes {
                schema.push("", vec![MessageChange { message: "m".into(), change: c }]);
            }
            Compat::new(schema).unwrap()
        }

        fn assert_matches_reference(compat: &Compat, inputs: &[&[u8]]) {
            let top = compat.current();
            for (from, to) in [(0, top), (top, 0)] {
                let program = compat.program("m", from, to).unwrap();
                for &raw in inputs {
                    let mut expected: Value = serde_json::from_slice(raw).unwrap();
                    program.apply_reference(&mut expected);
                    let out = program.rewrite(raw).unwrap();
                    let got: Value = serde_json::from_slice(&out).unwrap();
                    assert_eq!(
                        canonical_hash(&got),
                        canonical_hash(&expected),
                        "FNV-1a mismatch (from={from}, to={to}) on {}",
                        String::from_utf8_lossy(raw)
                    );
                    assert_eq!(got, expected);
                }
            }
        }

        #[test]
        fn api_compat_parity_swar_value_and_string_boundaries() {
            let compat = build_schema(vec![
                Change::Rename { path: "/target".into(), to: "renamed".into() },
                Change::Add { path: "/added".into(), default: json!("ok") },
                Change::Remove { path: "/drop_me".into(), default: json!(0) },
            ]);
            let mut cases: Vec<Vec<u8>> = Vec::new();
            // Exercise quotes, backslashes, braces, and UTF-8 at every alignment mod 8.
            for pad in 0..16usize {
                let prefix = "x".repeat(pad);
                let doc = json!({
                    "skip_obj": {
                        "p": prefix,
                        "esc_quote": format!("{prefix}\\\"not_end}}\"{prefix}"),
                        "esc_bs_then_end": format!("{prefix}\\\\"),
                        "braces_in_str": format!("{prefix}{{[[}}]}}{prefix}"),
                        "nested": [{"a": [1, 2, {"k": format!("{prefix}\\\"\\\\\"}}")}]}],
                        "utf8": format!("{prefix}日本語🚀{prefix}"),
                    },
                    "drop_me": {"deep": [format!("{prefix}\\\""), {"z": "}"}]},
                    "target": format!("{prefix}val"),
                    "日本語キー": 42,
                    "after": [true, false, null, -0, 1234567890123456789i64],
                });
                cases.push(serde_json::to_vec(&doc).unwrap());
                cases.push(serde_json::to_vec_pretty(&doc).unwrap());
            }
            // Escaped key that matches after unescaping, plus trailing newline framing.
            cases.push(
                br#"{"tar\u0067et":1,"skip":{"a":"\"}"}}
"#
                .to_vec(),
            );
            let slices: Vec<&[u8]> = cases.iter().map(Vec::as_slice).collect();
            assert_matches_reference(&compat, &slices);

            // Invalid UTF-8 inside an unescaped key must still report Malformed.
            let bad_utf8: &[u8] = &[b'{', b'"', 0xff, 0xfe, b'"', b':', b'1', b'}'];
            assert!(compat.translate("m", 0, compat.current(), bad_utf8).is_err());
        }

        #[test]
        fn api_compat_parity_move_oscillations_and_partial_slow() {
            // Test oscillation lengths 1..=8 for both depth-1 (`from.len()==1`) and
            // depth-2 (`from.len()==2`) moves, interleaved with commuting Add/Remove/Rename.
            let docs = [
                json!({"a": 1, "keep": [1, 2, {"x": "}"}]}),
                json!({"b": {"c": 2}, "keep": "v"}),
                json!({"a": 1, "b": {"c": 2}, "keep": true}),
                json!({"a": 1, "b": 99, "keep": null}),
                json!({"keep": "neither"}),
                json!({"p": {"a": 1}, "q": {"b": 2}, "keep": 7}),
                json!({"p": {"a": 1}, "q": 5, "keep": 7}),
                json!([1, 2, 3]),
                json!(null),
                json!(42),
            ];
            let raw_docs: Vec<Vec<u8>> =
                docs.iter().map(|d| serde_json::to_vec(d).unwrap()).collect();
            let slices: Vec<&[u8]> = raw_docs.iter().map(Vec::as_slice).collect();

            for count in 1..=8usize {
                let mut changes_d1 = Vec::new();
                let mut changes_d2 = Vec::new();
                for step in 0..count {
                    if step % 2 == 0 {
                        changes_d1.push(Change::Move { from: "/a".into(), path: "/b/c".into() });
                        changes_d2.push(Change::Move { from: "/p/a".into(), path: "/q/b".into() });
                    } else {
                        changes_d1.push(Change::Move { from: "/b/c".into(), path: "/a".into() });
                        changes_d2.push(Change::Move { from: "/q/b".into(), path: "/p/a".into() });
                    }
                    changes_d1
                        .push(Change::Add { path: format!("/f{step}"), default: json!(step) });
                    changes_d1
                        .push(Change::Remove { path: format!("/f{step}"), default: json!(step) });
                }
                assert_matches_reference(&build_schema(changes_d1), &slices);
                assert_matches_reference(&build_schema(changes_d2), &slices);
            }

            // Rename + default targeting keys that PartialSlow also moves.
            let tricky = build_schema(vec![
                Change::Rename { path: "/old_a".into(), to: "a".into() },
                Change::Add { path: "/a".into(), default: json!("def_a") },
                Change::Move { from: "/a".into(), path: "/loc/a".into() },
            ]);
            let tricky_inputs: &[&[u8]] = &[
                br#"{"old_a":"from_old","other":1}"#,
                br#"{"other":2}"#,
                br#"{"a":"dropped_by_rename","old_a":"winner","loc":{"k":1}}"#,
                br#"{"loc":123,"old_a":"blocked"}"#,
            ];
            assert_matches_reference(&tricky, tricky_inputs);
        }

        #[test]
        fn api_compat_parity_leaf_conv_fusion_and_scalar_edge_cases() {
            // MapValue chains: cyclic, collapsing to identity, escaped input, floats/ints/bools.
            let map_chain = build_schema(vec![
                Change::RenameValue { path: "/v".into(), from: json!("blue"), to: json!("azure") },
                Change::RenameValue { path: "/v".into(), from: json!("azure"), to: json!("cyan") },
                Change::RenameValue { path: "/v".into(), from: json!("cyan"), to: json!("blue") },
                Change::RenameValue { path: "/n".into(), from: json!(1), to: json!(2) },
                Change::RenameValue { path: "/n".into(), from: json!(1.0), to: json!(3.5) },
                Change::RenameValue { path: "/b".into(), from: json!(true), to: json!(false) },
                Change::RenameValue { path: "/u".into(), from: json!(null), to: json!("none") },
            ]);
            let map_inputs: &[&[u8]] = &[
                br#"{"v":"blue","n":1,"b":true,"u":null}"#,
                br#"{"v":"azure","n":1.0,"b":false,"u":"x"}"#,
                br#"{"v":"\u0062lue","n":1.00,"b":1,"u":0}"#,
                br#"{"v":"cyan","n":-0,"b":"true","u":[]}"#,
                br#"{"v":"other","n":1e0,"b":null,"u":{}}"#,
            ];
            assert_matches_reference(&map_chain, map_inputs);

            // Oscillating NumberToString / StringToNumber, BoolToNumber / NumberToBool,
            // and cancelling Wrap / Unwrap + Nest / Unnest.
            let conv_chain = build_schema(vec![
                Change::Retype {
                    path: "/a".into(),
                    up: Conversion::NumberToString,
                    down: Conversion::StringToNumber,
                },
                Change::Retype {
                    path: "/a".into(),
                    up: Conversion::StringToNumber,
                    down: Conversion::NumberToString,
                },
                Change::Retype {
                    path: "/a".into(),
                    up: Conversion::NumberToString,
                    down: Conversion::StringToNumber,
                },
                Change::Retype {
                    path: "/b".into(),
                    up: Conversion::BoolToNumber,
                    down: Conversion::NumberToBool,
                },
                Change::Retype {
                    path: "/b".into(),
                    up: Conversion::NumberToBool,
                    down: Conversion::BoolToNumber,
                },
                Change::Retype {
                    path: "/w".into(),
                    up: Conversion::Wrap,
                    down: Conversion::Unwrap,
                },
                Change::Retype {
                    path: "/w".into(),
                    up: Conversion::Unwrap,
                    down: Conversion::Wrap,
                },
                Change::Retype {
                    path: "/k".into(),
                    up: Conversion::Nest { key: "inner".into() },
                    down: Conversion::Unnest { key: "inner".into() },
                },
                Change::Retype {
                    path: "/k".into(),
                    up: Conversion::Unnest { key: "inner".into() },
                    down: Conversion::Nest { key: "inner".into() },
                },
            ]);
            let conv_inputs: &[&[u8]] = &[
                br#"{"a":0,"b":true,"w":1,"k":"v"}"#,
                br#"{"a":-0,"b":false,"w":[1,2],"k":{"inner":9}}"#,
                br#"{"a":1.0,"b":0,"w":[],"k":{}}"#,
                br#"{"a":"42","b":7,"w":null,"k":null}"#,
                br#"{"a":"-7","b":-0.0,"w":"s","k":[]}"#,
                br#"{"a":"01","b":0.5,"w":true,"k":3}"#,
                br#"{"a":"1e2","b":"0","w":false,"k":"a"}"#,
                br#"{"a":"12345678901234567890","b":null,"w":0,"k":0}"#,
                br#"{"a":"not_a_num","b":[],"w":{},"k":true}"#,
                br#"{"a":"\u0034\u0032","b":{},"w":9,"k":8}"#,
                br#"{"a":null,"b":"1","w":1,"k":1}"#,
            ];
            assert_matches_reference(&conv_chain, conv_inputs);
        }

        #[test]
        fn api_compat_parity_overflow_defaults_and_wide_table() {
            // 80 defaults (exceeds 64-bit inline bitmask) + 12 removals (exceeds linear lookup).
            let mut changes = Vec::new();
            for i in 0..80usize {
                changes.push(Change::Add { path: format!("/def_{i:02}"), default: json!(i) });
            }
            for i in 0..12usize {
                changes.push(Change::Remove { path: format!("/rm_{i:02}"), default: json!(i) });
            }
            let compat = build_schema(changes);
            let mut obj = Map::new();
            obj.insert("def_00".into(), json!("present"));
            obj.insert("def_63".into(), json!("edge_lo"));
            obj.insert("def_64".into(), json!("edge_hi"));
            obj.insert("def_79".into(), json!("last"));
            obj.insert("rm_05".into(), json!("gone"));
            obj.insert("keep".into(), json!([1, 2, 3]));
            let bytes = serde_json::to_vec(&Value::Object(obj)).unwrap();
            assert_matches_reference(&compat, &[bytes.as_slice(), b"{}"]);
        }

        #[test]
        fn api_compat_parity_version_dates_and_broadcast() {
            // Leap year and calendar boundary checks for fast ApiDate::parse.
            for good in ["0000-01-01", "2000-02-29", "2024-02-29", "2026-12-31", "9999-12-31"] {
                assert_eq!(ApiDate::parse(good).unwrap().to_string(), good);
            }
            for bad in [
                "1900-02-29",
                "2100-02-29",
                "2026-02-29",
                "2026-04-31",
                "2026-00-01",
                "2026-13-01",
                "2026-01-00",
                "2026-01-32",
                "2026-1-01",
                "2026-01-1",
                "2026:01:01",
                "202a-01-01",
                "2026-0a-01",
                "2026-01-0a",
            ] {
                assert!(ApiDate::parse(bad).is_err(), "{bad} should fail");
            }

            // Broadcast cache parity across repeated peers, shared chains, and out-of-range rev.
            let compat = build_schema(vec![
                Change::Rename { path: "/a".into(), to: "b".into() },
                Change::Fill { path: "/c".into(), default: json!(1), direction: Direction::Up },
            ]);
            let mut b = compat.broadcast("m", 2, br#"{"b":9}"#);
            assert_eq!(&*b.for_peer(2).unwrap(), br#"{"b":9}"#);
            assert_eq!(&*b.for_peer(1).unwrap(), br#"{"b":9}"#);
            assert_eq!(&*b.for_peer(0).unwrap(), br#"{"a":9}"#);
            assert_eq!(&*b.for_peer(0).unwrap(), br#"{"a":9}"#);
            assert_eq!(b.translations(), 1);
            assert!(b.for_peer(99).is_err());
        }
    }
}
